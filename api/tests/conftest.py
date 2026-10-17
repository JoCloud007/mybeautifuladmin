"""Environnement de la suite santé — zéro base de données, zéro SSH.

Importé par pytest avant les modules de tests :
  * il force SECRET_KEY / VAULT_KEY pour que app.config n'essaie pas de
    créer /data/keys (volume qui n'existe que dans le conteneur API) —
    l'import de app.health (bus + db) reste donc possible hors Docker ;
  * il fige la locale « C » pour l'heure : le parseur dmesg « humain »
    (dmesg -T) découpe ses dates avec %a/%b anglais ;
  * les tests n'utilisent que des fonctions pures et des faux relevés
    (aucune connexion PostgreSQL, aucun client SSH) — app.db crée un
    moteur SQLAlchemy paresseux qui ne se connecte jamais.

Lancement : cd api && python -m pytest tests -q
(requiert pytest, fourni hors requirements.txt de production)
"""
import locale
import os

os.environ["SECRET_KEY"] = "pytest-secret-not-used-in-production"
os.environ["VAULT_KEY"] = "pytest-vault-not-used-in-production"

try:
    locale.setlocale(locale.LC_TIME, "C")
except locale.Error:  # pragma: no cover - plateforme sans locale C
    pass
