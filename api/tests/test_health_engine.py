"""Tests du moteur santé (api/app/health.py) — niveau fonctions pures.

Classification du journal, stabilité des signatures normalisées, scoring
glissant des montages (plongée KO puis remontée progressive), détection de
freeze aux seuils, santé des sauvegardes et score global plafonné. Aucune
base, aucun SSH : les fonctions testées ne font aucune I/O et l'horloge est
injectée en argument.
"""
from __future__ import annotations

import pytest

from app import health as engine
from app.health import (D_STATE_SECONDS, MOUNT_CRITICAL_KO, ZOMBIE_THRESHOLD,
                        backup_analysis, classify_log, classify_logs,
                        global_score, mount_analysis, mount_entry_score,
                        normalize, process_analysis)

NOW = 1_715_000_000.0


# --------------------------------------------------------------- signatures
def test_normalize_neutralise_les_chiffres_et_stabilise():
    a = normalize("NFS server 192.168.1.10 not responding, attempt 3")
    b = normalize("nfs server 10.0.0.99 not responding, attempt 42")
    assert a == b                      # même panne → même signature
    assert "#" in a and " " not in a   # chiffres → #, espaces → _


def test_classification_familles_attendues():
    cases = [
        ("nfs: server 10.0.0.5 not responding still trying", "nfs"),
        ("mount: NFS timed out", "nfs"),
        ("blk_update_request: I/O error, dev sda, sector 0", "io"),
        ("Buffer I/O error on dev dm-0", "io"),
        ("EXT4-fs error (device sda1): ext4_find_entry", "io"),
        ("traps: nginx[123] general protection fault ip:4046", "segfault"),
        ("systemd[1]: Failed to start Docker Application Container Engine.", "systemd"),
        ("Unit entered failed state.", "systemd"),
    ]
    for message, kind in cases:
        matched = classify_log({"source": "journal", "message": message})
        assert matched is not None, message
        assert matched[0] == kind, (message, matched)
        assert matched[1]["severity"] in ("critical", "warning", "info")


def test_oom_passe_par_les_evenements_dedies_pas_deux_fois():
    oom_line = "Out of memory: Killed process 4242 (python3)"
    # En dmesg : ignorée (les événements @@oom la portent déjà).
    assert classify_log({"source": "dmesg", "message": oom_line}) is None
    # En journal : comptée, famille oom.
    kind, qualif = classify_log({"source": "journal", "message": oom_line})
    assert kind == "oom" and qualif["severity"] == "critical"


def test_ligne_banale_non_classee():
    assert classify_log({"source": "dmesg", "message": "bridge: filtering packets"}) is None
    assert classify_log({"source": "journal", "message": ""}) is None


def test_signatures_stables_et_dedupliquees_entre_deux_passes():
    message = "nfs: server 10.0.0.5 not responding"
    line_a = {"source": "journal", "ts": NOW - 120, "message": message, "raw": message}
    line_b = dict(line_a, ts=NOW - 60)
    specs, seen = classify_logs([line_a, line_b], [], {}, NOW)
    (spec,) = specs
    assert spec["signature"] == "log.nfs." + normalize(message)
    assert spec["family"] == "log" and spec["severity"] == "warning"
    assert spec["count"] == 2  # deux occurrences nouvelles dans la même passe
    # Relecture des mêmes lignes à la sonde suivante : dédupliquées par
    # timestamp — la signature ne compte plus rien.
    specs2, _ = classify_logs([line_a, line_b], [], seen, NOW)
    assert specs2 == []


def test_auth_agrege_en_un_seul_constat():
    logs = [
        {"source": "journal", "ts": NOW, "message": "Failed password for root from 1.2.3.4",
         "raw": "Failed password for root from 1.2.3.4"},
        {"source": "journal", "ts": NOW + 1, "message": "Invalid user admin from 5.6.7.8",
         "raw": "Invalid user admin from 5.6.7.8"},
    ]
    specs, _ = classify_logs(logs, [], {}, NOW)
    sigs = {s["signature"] for s in specs}
    assert sigs == {"log.auth"}  # une signature fixe, pas une par tentative
    (spec,) = specs
    assert spec["count"] == 2


def test_lignes_sans_horodatage_dedupliquees_par_empreinte():
    raw = "[9.9] md/raid1: md0: not clean — resync en cours"
    line = {"source": "dmesg", "ts": None, "message": raw, "raw": raw}
    specs, seen = classify_logs([line], [], {}, NOW)
    assert len(specs) == 1
    specs2, _ = classify_logs([line], [], seen, NOW)
    assert specs2 == []  # même empreinte brute : pas de double comptage


def test_oom_events_deviennt_des_constats_dedies():
    oom = [{"ts": NOW, "message": "Killed process 7 (mysqld)",
            "pid": 7, "process": "mysqld"}]
    specs, _ = classify_logs([], oom, {}, NOW)
    (spec,) = specs
    assert spec["signature"] == "log.oom.mysqld"
    assert spec["severity"] == "critical"
    assert spec["count"] == 1
    assert spec["source_ref"] == f"journal:{int(NOW)}"


# ------------------------------------------------------- scoring des montages
def test_score_montage_plongee_puis_remontee_progressive():
    # Un montage historiquement sain (10 OK) encaisse trois KO consécutifs :
    # le score plonge (×0,5 par KO, ratio qui s'érode) puis remonte à chaque
    # OK sans jamais retrouver 100 d'un coup.
    entry = {"ok_count": 10, "total_count": 10, "consecutive_ko": 0,
             "since": NOW - 3600, "fstype": "nfs4", "device": "10.0.0.5:/export"}
    s0 = mount_entry_score(dict(entry), True, NOW)["score"]
    assert s0 == 100.0

    e1 = mount_entry_score(dict(entry), False, NOW + 60)
    assert e1["consecutive_ko"] == 1
    assert e1["ok_ratio_7d"] == round(10 / 11, 4)
    assert e1["score"] == round(100.0 * 0.5 * (10 / 11), 1) == 45.5

    e2 = mount_entry_score(dict(e1), False, NOW + 120)
    assert e2["consecutive_ko"] == 2
    assert e2["score"] < e1["score"]           # plongée

    e3 = mount_entry_score(dict(e2), False, NOW + 180)
    assert e3["consecutive_ko"] == 3
    assert e3["score"] < e2["score"]           # et ça continue de descendre

    e4 = mount_entry_score(dict(e3), True, NOW + 240)
    assert e4["consecutive_ko"] == 0           # retour OK remet le compteur
    assert e4["ok_count"] == 11 and e4["total_count"] == 14
    assert e4["score"] == round(100.0 * (11 / 14), 1) == 78.6

    e5 = mount_entry_score(dict(e4), True, NOW + 300)
    assert e5["score"] > e4["score"]           # remontée progressive
    assert e5["score"] < 100.0                 # …mais pas d'un coup


def test_score_montage_fenetre_sept_jours_remise_a_zero():
    old = {"since": NOW - 8 * 86400, "ok_count": 3, "total_count": 9,
           "consecutive_ko": 2}
    entry = mount_entry_score(old, True, NOW)
    assert entry["since"] == NOW               # fenêtre expirée → réinitialisée
    assert entry["ok_count"] == 1 and entry["total_count"] == 1
    assert entry["ok_ratio_7d"] == 1.0
    assert entry["score"] == 100.0


def test_mount_analysis_premier_ko_en_avertissement_puis_critique():
    mount = {"mount": "/srv/nfs", "fstype": "nfs4", "device": "10.0.0.5:/export",
             "status": "KO", "error": "timeout"}
    # Passe 1 : KO isolé → warning, signature mount.<nom>.ko.
    entries, findings, recovered = mount_analysis([mount], {}, NOW)
    assert recovered == []
    (finding,) = findings
    assert finding["signature"] == "mount./srv/nfs.ko"
    assert finding["family"] == "mount"
    assert finding["severity"] == "warning"    # 1 KO < MOUNT_CRITICAL_KO
    assert finding["ts"] == NOW

    # Passe 2 : KO consécutif → critical dès MOUNT_CRITICAL_KO échecs.
    entries2, findings2, _ = mount_analysis([mount], entries, NOW + 60)
    (critical,) = findings2
    assert critical["signature"] == "mount./srv/nfs.ko"
    assert critical["severity"] == "critical"
    assert entries2["/srv/nfs"]["consecutive_ko"] == MOUNT_CRITICAL_KO


def test_mount_analysis_stale_critique_immediat():
    mount = {"mount": "/srv/nfs", "fstype": "nfs4", "status": "STALE",
             "error": "Stale file handle"}
    _, findings, recovered = mount_analysis([mount], {}, NOW)
    assert recovered == []
    (finding,) = findings
    assert finding["signature"] == "mount./srv/nfs.stale"
    assert finding["severity"] == "critical"   # sans attendre deux échecs


def test_mount_analysis_retour_ok_cloture_et_notifie():
    prev = {"/srv/nfs": {"consecutive_ko": 2, "ok_count": 0, "total_count": 2,
                         "since": NOW - 600}}
    mount = {"mount": "/srv/nfs", "fstype": "nfs4", "status": "OK", "error": None}
    entries, findings, recovered = mount_analysis([mount], prev, NOW)
    assert findings == []
    assert recovered == ["/srv/nfs"]
    assert entries["/srv/nfs"]["consecutive_ko"] == 0
    assert entries["/srv/nfs"]["status"] == "OK"


def test_mount_analysis_montage_suivi_absent_du_releve():
    prev = {"/srv/nfs": {"consecutive_ko": 0, "ok_count": 4, "total_count": 4,
                         "since": NOW - 600}}
    other = {"mount": "/mnt/autre", "fstype": "cifs", "status": "OK", "error": None}
    _, findings, _ = mount_analysis([other], prev, NOW)
    (absent,) = findings
    assert absent["signature"] == "mount./srv/nfs.absent"
    assert absent["severity"] == "warning"


def test_mount_analysis_releve_entierement_vide_ne_crie_pas_absent():
    # Un relevé vide (sonde partielle) ne déclenche pas de faux « absent ».
    _, findings, _ = mount_analysis([], {"/srv/nfs": {"consecutive_ko": 0}}, NOW)
    assert findings == []


# ------------------------------------------------------------ freeze process
def _d(pid: int, etimes: int, comm: str = "nfsd", wchan: str = "rpcio_wait") -> dict:
    return {"pid": pid, "ppid": 1, "wchan": wchan, "etimes": etimes,
            "stat": "D", "comm": comm}


def test_process_d_etat_au_dela_de_soixante_secondes():
    findings, _ = process_analysis({"d_state": [_d(100, D_STATE_SECONDS + 30)]},
                                   None, 4, 30.0, 1.0, [], NOW)
    (finding,) = findings
    assert finding["signature"] == "process.dstate.nfsd"
    assert finding["severity"] == "warning"    # < 10 min en D
    assert finding["source_ref"] == "pid:100"
    assert "rpcio_wait" in finding["detail"]


def test_process_d_etat_en_dessous_du_seuil_est_ignore():
    findings, _ = process_analysis({"d_state": [_d(100, D_STATE_SECONDS - 1)]},
                                   None, 4, 30.0, 1.0, [], NOW)
    assert findings == []


def test_process_d_etat_critique_apres_dix_minutes():
    findings, _ = process_analysis({"d_state": [_d(200, 700)]},
                                   None, 4, 30.0, 1.0, [], NOW)
    (finding,) = findings
    assert finding["severity"] == "critical"


def test_zombies_seuil_cinq_exclus():
    zombies = [{"pid": i, "ppid": 1, "wchan": "do_exit", "etimes": i,
                "stat": "Z", "comm": "worker"} for i in range(1, ZOMBIE_THRESHOLD + 1)]
    assert process_analysis({"d_state": [], "zombies": zombies},
                            None, 4, None, None, [], NOW)[0] == []
    zombies.append({"pid": 99, "ppid": 1, "wchan": "do_exit", "etimes": 9,
                    "stat": "Z", "comm": "worker"})
    findings, _ = process_analysis({"d_state": [], "zombies": zombies},
                                   None, 4, None, None, [], NOW)
    (finding,) = findings
    assert finding["signature"] == "process.zombies"
    assert finding["severity"] == "warning"


def test_freeze_stall_charge_sans_cpu():
    # load.1 > 4 × CPU avec cpu.usage < 20 % : stall I/O typique.
    findings, _ = process_analysis({}, None, 2, 10.0, 12.0, [], NOW)
    (stall,) = [f for f in findings if f["signature"] == "process.load_stall"]
    assert stall["severity"] == "critical"
    # Aux limites : load == 4×CPU (pas strictement supérieur) → rien ;
    # CPU ≥ 20 % → rien ; moyenne CPU inconnue → rien.
    assert process_analysis({}, None, 2, 10.0, 8.0, [], NOW)[0] == []
    assert process_analysis({}, None, 2, 25.0, 12.0, [], NOW)[0] == []
    assert process_analysis({}, None, 2, None, 12.0, [], NOW)[0] == []


def test_cpu_fige_memes_pids_sur_deux_sondes():
    current = [_d(100, 300), _d(101, 200)]
    findings, _ = process_analysis({"d_state": current}, current,
                                   4, 40.0, 1.0, [], NOW)
    (frozen,) = [f for f in findings if f["signature"] == "process.frozen"]
    assert frozen["severity"] == "critical"
    # PIDs différents entre les deux passes : pas de faux freeze.
    other = [_d(200, 300)]
    assert [f for f in process_analysis({"d_state": other}, current,
                                         4, 40.0, 1.0, [], NOW)[0]
            if f["signature"] == "process.frozen"] == []


def test_freeze_correle_les_montages_ko_dans_le_detail():
    findings, _ = process_analysis({"d_state": [_d(100, 90)]}, None, 4, 30.0,
                                   1.0, ["/srv/nfs"], NOW)
    assert "Corrélé aux montages KO" in findings[0]["detail"]
    assert "/srv/nfs" in findings[0]["detail"]


def test_cache_procs_prev_borne_et_trie():
    d_procs = [_d(pid, 1000 - pid) for pid in range(1, 41)]  # 40 processus en D
    zombies = [{"pid": 500, "ppid": 1, "wchan": "do_exit", "etimes": 5,
                "stat": "Z", "comm": "z"}]
    _, cache = process_analysis({"d_state": d_procs, "zombies": zombies},
                                None, 4, None, None, [], NOW)
    assert len(cache) == engine.PROC_CACHE_SIZE
    etimes = [c["etimes"] for c in cache]
    assert etimes == sorted(etimes, reverse=True)   # les plus anciens d'abord
    assert {"pid", "comm", "stat", "etimes"} <= set(cache[0])


# ------------------------------------------------------------- sauvegardes
def test_backup_echec_retard_puis_never():
    failed = [{"source": "pbs", "type": "backup", "target": "vm/101",
               "status": "failed", "started": NOW - 3600, "ended": NOW - 3500}]
    specs, state, fresh = backup_analysis(failed, {}, 24.0, NOW)
    (spec,) = specs
    assert spec["signature"] == "backup.pbs.vm_#.failed"
    assert spec["severity"] == "critical"
    assert fresh == set()

    # Reprise : dernier succès il y a 48 h pour un RPO de 24 h → retard
    # (warning tant qu'on reste sous 3 × RPO).
    ok_48h = [{"source": "pbs", "type": "backup", "target": "vm/101",
               "status": "OK", "started": NOW - 48 * 3600}]
    specs, _, _ = backup_analysis(ok_48h, state, 24.0, NOW)
    (late,) = specs
    assert late["signature"] == "backup.pbs.vm_#.late"
    assert late["severity"] == "warning"

    # Tâche Synology sans aucune preuve de succès → « never ».
    never = [{"source": "synology", "name": "Tâche A", "last_result": "",
              "last_backup": None}]
    (spec,) = backup_analysis(never, {}, 24.0, NOW)[0]
    assert spec["signature"].startswith("backup.synology.")
    assert spec["signature"].endswith(".never")
    assert spec["severity"] == "warning"


def test_backup_retard_critique_au_dela_de_trois_rpo():
    very_old = [{"source": "pbs", "type": "backup", "target": "vm/101",
                 "status": "OK", "started": NOW - 100 * 3600}]
    (spec,) = backup_analysis(very_old, {}, 24.0, NOW)[0]
    assert spec["signature"].endswith(".late")
    assert spec["severity"] == "critical"


def test_backup_tache_disparue_mais_historique_en_retard():
    # La tâche a quitté les relevés : l'historique backups_state maintient
    # la détection d'absence de succès depuis plus de RPO.
    state = {"pbs.vieux": {"label": "vieux", "source": "pbs",
                           "last_success": NOW - 72 * 3600}}
    (spec,) = backup_analysis([], state, 24.0, NOW)[0]
    assert spec["signature"] == "backup.pbs.vieux.late"


def test_backup_tache_en_cours_n_est_pas_signalee():
    running = [{"source": "pbs", "type": "backup", "target": "vm/101",
                "status": "RUNNING", "started": NOW - 60}]
    specs, _, fresh = backup_analysis(running, {}, 24.0, NOW)
    assert specs == []
    assert fresh == {"pbs.vm_#"}


# ------------------------------------------------------------- score global
def test_score_global_bareme_et_plafonds():
    assert global_score(0, 0, 0, 0) == 100
    assert global_score(1, 2, 0, 0) == 100 - 15 - 2 * 5          # 75
    assert global_score(0, 0, 1, 1) == 100 - 25 - 30             # 45
    assert global_score(10, 20, 4, 3) == 0                       # plancher 0
    assert global_score(1000, 1000, 100, 100) == 0
    assert 0 <= global_score(7, 3, 2, 1) <= 100
