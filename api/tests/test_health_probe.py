"""Tests du parseur de la sonde de santé (api/app/collectors/health.py).

Tout est pur : on lui soumet des sorties factices de HEALTH_PROBE (texte à
marqueurs @@section, comme produites par un vrai hôte Linux) et on vérifie
le découpage, l'horodatage, la vivacité des montages et l'extraction des
processus. Aucune I/O, aucun SSH : l'horloge est injectée via parse(now=…).
"""
from __future__ import annotations

from datetime import datetime, timedelta, timezone

import pytest

from app.collectors.health import HEALTH_PROBE, parse
from app.collectors.linux import split_sections

NOW = 1_715_000_000.0  # epoch figé : parse doit être pur, jamais time.time()


# ------------------------------------------------------------- découpage @@
def test_split_sections_delimite_les_sections_double_arobase():
    raw = (
        "ligne avant toute section\n"
        "@@journal\n2024-05-01T10:00:00 err A\n2024-05-01T10:00:01 err B\n"
        "@@dstate\n 1 0 - 10 S init\n"
        "@@end\n"
    )
    sec = split_sections(raw)
    # Lignes sans section connue : rangées sous « _ » (jamais perdues).
    assert sec["_"] == ["ligne avant toute section"]
    assert sec["journal"] == ["2024-05-01T10:00:00 err A", "2024-05-01T10:00:01 err B"]
    assert sec["dstate"] == [" 1 0 - 10 S init"]
    assert sec["end"] == []


def test_probe_declare_les_huit_sections_attendues():
    # Garde-fou de contrat : si la sonde change ses marqueurs, le parseur
    # et le moteur doivent suivre — on l'attrape ici plutôt qu'en prod.
    for section in ("journal", "dmesg", "mounts", "mountstat",
                    "df_nfs", "dstate", "oom", "staled"):
        assert f"@@{section}" in HEALTH_PROBE
    assert "@@end" in HEALTH_PROBE


def test_parse_sur_sortie_vide_renvoie_structure_complete():
    out = parse("", now=NOW)
    assert out["ts"] == NOW
    assert out["logs"] == []
    assert out["mounts"] == []
    assert out["d_state"] == []
    assert out["zombies"] == []
    assert out["oom"] == []
    assert out["d_state_count"] == 0
    assert out["zombie_count"] == 0
    assert out["mount_stale_count"] == 0
    assert out["log_error_count"] == 0


# ------------------------------------------------------------------- journal
def test_journal_horodate_iso_avec_fuseau():
    # journalctl -o short-iso avec décalage +0200 : epoch absolu vérifiable.
    raw = "@@journal\n2024-05-01T10:00:00+0200 srv1 systemd[1]: Failed to start foo.service\n"
    out = parse(raw, now=NOW)
    (entry,) = out["logs"]
    expected = datetime(
        2024, 5, 1, 10, 0, 0, tzinfo=timezone(timedelta(hours=2))
    ).timestamp()
    assert entry["ts"] == pytest.approx(expected)
    assert entry["source"] == "journal"
    assert entry["level"] == "err"  # journalctl -p err : niveau plancher
    assert entry["message"] == "srv1 systemd[1]: Failed to start foo.service"


def test_journal_horodate_sans_fuseau_renvoie_un_epoch():
    # short-iso sans décalage (conteneurs simplistes) : horodatage naïf,
    # converti dans le fuseau de l'API — on teste la présence, pas la valeur.
    raw = "@@journal\n2024-05-01T10:00:00 Failed to start bar.service\n"
    entry = parse(raw, now=NOW)["logs"][0]
    assert isinstance(entry["ts"], float)
    assert entry["message"].endswith("Failed to start bar.service")


def test_dmesg_iso_et_monotone():
    raw = (
        "@@dmesg\n"
        "2024-05-01T08:00:00.123456+00:00 EXT4-fs error (dev sda1)\n"
        "[12345.678901] nfs: server 10.0.0.5 not responding\n"
        "ligne sans horodatage du tout\n"
    )
    logs = parse(raw, now=NOW)["logs"]
    by_msg = {entry["message"]: entry for entry in logs}
    iso = by_msg["EXT4-fs error (dev sda1)"]
    expected = datetime(
        2024, 5, 1, 8, 0, 0, 123456, tzinfo=timezone.utc
    ).timestamp()
    assert iso["ts"] == pytest.approx(expected)
    assert iso["level"] == "warning"  # « error » figure dans les mauvais mots
    mono = by_msg["nfs: server 10.0.0.5 not responding"]
    assert mono["ts"] is None  # horloge monotone : non convertible sans uptime
    assert mono["source"] == "dmesg"
    assert mono["level"] == "info"  # pas de mauvais mot dans ce message
    assert by_msg["ligne sans horodatage du tout"]["level"] == "info"


def test_dmesg_format_humain_dash_T():
    raw = "@@dmesg\n[Wed May  1 10:00:00 2024] Out of memory: Killed process 42 (python3)\n"
    logs = parse(raw, now=NOW)["logs"]
    assert len(logs) == 1
    # 1er mai 2024 10:00 UTC (locale C : %a/%b anglais figés par conftest).
    expected = datetime(2024, 5, 1, 10, 0, 0, tzinfo=timezone.utc).timestamp()
    # Horodatage naïf interprété dans le fuseau local : on vérifie qu'il est
    # proche de l'epoch attendu, à l'écart de fuseau près (± 14 h max).
    assert abs(logs[0]["ts"] - expected) < 14 * 3600
    assert logs[0]["message"] == "Out of memory: Killed process 42 (python3)"


# ----------------------------------------------------------------- montages
MOUNTS_OK = "/srv/nfs|nfs4|10.0.0.5:/export"
MOUNTS_KO = "/mnt/cifs|cifs|//10.0.0.6/partage"


def _raw_mounts(*, mountstat: str, staled: str = "", df: str = "") -> str:
    return (
        f"@@mounts\n{MOUNTS_OK}\n{MOUNTS_KO}\n"
        f"@@mountstat\n{mountstat}\n"
        f"@@df_nfs\n{df}\n"
        f"@@staled\n{staled}\n"
    )


def _mount(out: dict, name: str) -> dict:
    return next(m for m in out["mounts"] if m["mount"] == name)


def test_vivacite_montage_ok_avec_capacites_df():
    # Format réel de la sonde @@mountstat : mnt|fstype|OK|err — le device
    # provient de l'inventaire @@mounts, pas du test statfs().
    raw = _raw_mounts(
        mountstat=f"{MOUNTS_OK.rsplit('|', 1)[0]}|OK|nfs4",
        df="/srv/nfs|10.0.0.5:/export 1073741824 536870912 536870912 50% /srv/nfs",
    )
    out = parse(raw, now=NOW)
    assert len(out["mounts"]) == 2  # les deux montages inventoriés sont là
    ok = _mount(out, "/srv/nfs")
    assert ok["status"] == "OK"
    assert ok["error"] is None
    assert ok["fstype"] == "nfs4"
    assert ok["device"] == "10.0.0.5:/export"
    assert ok["total"] == 1073741824
    assert ok["used"] == 536870912
    assert ok["available"] == 536870912
    assert ok["percent"] == 50.0


def test_vivacite_montage_ko_statfs_en_echec():
    raw = _raw_mounts(mountstat=f"{MOUNTS_KO}|KO|mount error(115): Operation now in progress")
    ko = _mount(parse(raw, now=NOW), "/mnt/cifs")
    assert ko["status"] == "KO"
    assert "Operation now in progress" in ko["error"]
    assert ko["total"] is None  # df absent : pas de capacité inventée


def test_vivacite_montage_stale_prioritaire_sur_lecture_ko():
    # statfs répond OK mais la lecture du répertoire tombe sur ESTALE :
    # le stale file handle est le diagnostic le plus précis → STALE.
    raw = _raw_mounts(
        mountstat=f"{MOUNTS_OK}|OK|nfs4",
        staled=f"{MOUNTS_OK}|KO|ls: cannot open '/srv/nfs': Stale file handle",
    )
    out = parse(raw, now=NOW)
    stale = _mount(out, "/srv/nfs")
    assert stale["status"] == "STALE"
    assert "Stale file handle" in stale["error"]
    assert out["mount_stale_count"] == 1


def test_vivacite_montage_stale_detecte_des_le_statfs():
    raw = _raw_mounts(mountstat=f"{MOUNTS_KO}|KO|stat: cannot statx: Stale file handle")
    out = parse(raw, now=NOW)
    assert _mount(out, "/mnt/cifs")["status"] == "STALE"
    assert out["mount_stale_count"] == 1


def test_vivacite_montage_jamais_teste_reste_ko():
    # Inventorié dans @@mounts mais absent des sections de test (sonde
    # partielle) : faute de preuve de vivacité, on présume l'indispo.
    raw = "@@mounts\n/orphan|nfs4|10.0.0.9:/data\n"
    out = parse(raw, now=NOW)
    (orphan,) = out["mounts"]
    assert orphan["status"] == "KO"
    assert orphan["error"] == "non testé"
    assert out["mount_stale_count"] == 0


def test_vivacite_montage_lecture_ok_apres_statfs_ko_ne_triche_pas():
    # statfs KO (vrai défaut) puis ls OK : statfs fait autorité, on reste KO.
    raw = _raw_mounts(
        mountstat=f"{MOUNTS_KO}|KO|host down",
        staled=f"{MOUNTS_KO}|OK|",
    )
    ko = _mount(parse(raw, now=NOW), "/mnt/cifs")
    assert ko["status"] == "KO"


def test_capacites_df_sur_chemin_contenant_espaces():
    raw = (
        "@@mounts\n/mnt/my nfs|nfs4|10.0.0.7:/pool\n"
        "@@mountstat\n/mnt/my nfs|nfs4|OK|nfs4\n"
        "@@df_nfs\n/mnt/my nfs|10.0.0.7:/pool 2000 1000 1000 50% /mnt/my nfs\n"
    )
    (mnt,) = parse(raw, now=NOW)["mounts"]
    assert mnt["mount"] == "/mnt/my nfs"
    assert mnt["total"] == 2000 and mnt["used"] == 1000
    assert mnt["available"] == 1000 and mnt["percent"] == 50.0


# ------------------------------------------------------------ D-state/zombies
def test_dstate_extraction_complete_avec_wchan():
    raw = (
        "@@dstate\n"
        "  1234     1 rpcio_wait        3600 D  nfsd\n"
        "   888     1 do_exit            120 Z  zombie_proc\n"
        "   999   500 blk_queue            90 D  my blocked worker\n"
    )
    out = parse(raw, now=NOW)
    assert out["d_state_count"] == 2
    assert out["zombie_count"] == 1
    d1, d2 = out["d_state"]
    assert d1["pid"] == 1234 and d1["ppid"] == 1
    assert d1["wchan"] == "rpcio_wait"       # le wchan est conservé
    assert d1["etimes"] == 3600
    assert d1["stat"] == "D"
    assert d1["comm"] == "nfsd"
    assert d2["comm"] == "my blocked worker"  # comm = fin de ligne, espaces inclus
    (z,) = out["zombies"]
    assert z["pid"] == 888 and z["stat"] == "Z"
    assert z["wchan"] == "do_exit"


def test_dstate_ignore_les_autres_etats_et_lignes_invalides():
    raw = (
        "@@dstate\n"
        "    7     0 -             100000 S  systemd\n"
        "   10     1 irq            200000 R  kworker\n"
        "pas du tout une ligne ps\n"
        "   11     1 x                   5 D  valide\n"
    )
    out = parse(raw, now=NOW)
    assert [p["pid"] for p in out["d_state"]] == [11]
    assert out["zombies"] == []


# ---------------------------------------------------------------------- OOM
def test_oom_extrait_pid_process_et_horodatage():
    raw = (
        "@@oom\n"
        "2024-05-01T09:30:00+0000 Out of memory: Killed process 4242 (python3) total-vm:9900MB\n"
        "[999.9] oom-killer invoked oom-killer: gfp_mask=0x…\n"
    )
    out = parse(raw, now=NOW)
    ev1, ev2 = out["oom"]
    assert ev1["pid"] == 4242 and ev1["process"] == "python3"
    expected = datetime(2024, 5, 1, 9, 30, 0, tzinfo=timezone.utc).timestamp()
    assert ev1["ts"] == pytest.approx(expected)
    assert ev2["pid"] is None and ev2["process"] is None  # pas de « killed process »
    assert ev2["ts"] is None


# ---------------------------------------------------------------- compteurs
def test_log_error_count_compte_erreurs_et_pas_les_infos():
    raw = (
        "@@journal\n"
        "2024-05-01T10:00:00+0000 Failed to start a.service\n"
        "2024-05-01T10:00:01+0000 Failed to start b.service\n"
        "@@dmesg\n"
        "[1.0] usb 1-1: reset high-speed USB device\n"  # badword « reset » → warning
        "[2.0] bridge: filtering packets\n"             # info
    )
    out = parse(raw, now=NOW)
    assert out["log_error_count"] == 3  # 2 journal (err) + 1 dmesg warning
    assert out["mount_stale_count"] == 0
