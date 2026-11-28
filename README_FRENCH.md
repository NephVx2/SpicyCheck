# SpicyCheck

🇬🇧 [English version](README.md)

Un script de maintenance Windows 11 tout-en-un, en une seule commande : diagnostic de santé complet (CPU, RAM, disques, GPU, réseau, batterie, uptime, journaux d'événements), nettoyage des fichiers temporaires, réparation système via DISM/SFC/BCD, optimisation des disques (TRIM/défragmentation, uniquement après identification certaine du type de disque), un rapport HTML avec tableau de bord **et un rapport JSON écrit à chaque exécution** — le tout suivi en direct dans une console à cadres ASCII et barres de progression, à la manière d'un outil style "fastfetch".

> Chaque décision de santé (`GOOD`/`MEDIUM`/`CRITICAL`) repose sur un seuil explicite, documenté ci-dessous, et une étape n'est affichée `OK` qu'avec une preuve positive : les verdicts DISM/SFC reposent sur le code de sortie **et** sur des motifs de message positifs (jamais sur l'absence d'un mot d'erreur), et un résultat indéterminé ou en échec est affiché `UNKNOWN`/`ERROR`, jamais `OK`. Côté disques, la règle directrice est l'asymétrie du risque : refaire un TRIM par erreur coûte peu, défragmenter un SSD ou un support amovible est le pire cas — donc **un disque n'est jamais défragmenté sans preuve positive qu'il est rotatif**, et dans le doute le volume est ignoré avec une raison explicite.

---

## Sommaire

- [Présentation](#présentation)
- [Captures d'écran](#captures-décran)
- [Comment fonctionne le diagnostic de santé](#comment-fonctionne-le-diagnostic-de-santé)
- [Les phases](#les-phases)
- [Notes techniques : détection DISM/SFC et décodage de sortie](#notes-techniques--détection-dismsfc-et-décodage-de-sortie)
- [Détection et optimisation des disques](#détection-et-optimisation-des-disques)
- [Prérequis](#prérequis)
- [Premier lancement](#premier-lancement-pas-à-pas)
- [Paramètres en ligne de commande](#paramètres-en-ligne-de-commande)
- [Rapports générés](#rapports-générés)
- [Déploiement multi-machines](#déploiement-multi-machines)
- [Dépannage](#dépannage)
- [Statut de validation](#statut-de-validation)

---

## Présentation

`SpicyCheck.ps1` exécute en une passe un cycle de maintenance Windows 11 complet : affichage des informations système (style fastfetch), diagnostic de santé (~19 contrôles indépendants sur une machine type), nettoyage des fichiers temporaires/caches, réparation système (DISM CheckHealth → ScanHealth si nécessaire → RestoreHealth conditionnel avec vérification → SFC scannow → contrôle de la configuration de démarrage), optimisation des disques (TRIM pour SSD, défragmentation pour les disques durs identifiés avec certitude, nettoyage du magasin de composants), puis génération d'un rapport HTML avec tableau de bord et d'un rapport JSON.

Chaque étape est journalisée (`maintenance_<horodatage>.log`, plus un `dism_<horodatage>.log` dédié) et chaque opération est classée par statut (`OK` / `WARN` / `ERROR` / `SKIP` / `UNKNOWN`), affiché en direct dans la console avec code couleur et repris à l'identique dans les rapports HTML et JSON.

La version du script est définie une seule fois (`$Script:Version`) et affichée dans la bannière, le rapport HTML et le rapport JSON. Le fichier s'appelle simplement `SpicyCheck.ps1`.

---

## Captures d'écran

<p align="center">
  <img src="https://raw.githubusercontent.com/NephVx2/SpicyCheck/main/screenshots/01-banner-sysinfo.png" width="49%">
  <img src="https://raw.githubusercontent.com/NephVx2/SpicyCheck/main/screenshots/05-html-report.png" width="49%">
</p>

D'autres captures (résumé final, détail complet des opérations) sont disponibles dans le dossier [`screenshots/`](screenshots/).

---

## Comment fonctionne le diagnostic de santé

Chaque contrôle est classé `GOOD` / `MEDIUM` / `CRITICAL` (ou `UNKNOWN` quand un composant essentiel n'a pas pu être lu). Un score pondéré unique alimente ensuite la console, le rapport HTML et le rapport JSON — **une seule source de données pour les trois**, donc les chiffres concordent toujours.

**Seuils appliqués par contrôle :**

| Contrôle | MEDIUM | CRITICAL |
|---|---|---|
| Charge CPU | > 75% | > 90% |
| Fréquence CPU (throttling) | < 40% de la fréquence de base | — |
| Zone thermique ACPI (par zone) | > 75°C | > 90°C |
| Utilisation RAM | > 75% | > 90% |
| Pagefile | > 70% | > 90% |
| Espace disque libre (volumes fixes) | < 20% | < 10% |
| Santé du stockage (par disque physique, `HealthStatus` Windows) | `Warning` | `Unhealthy` (`Unknown`/vide → `UNKNOWN`) |
| GPU | le pilote signale un code d'erreur / statut ≠ `OK` | — |
| Carte réseau (physique, active) | pas d'adresse IPv4 | — |
| Ping passerelle (3 échos) | > 100 ms, ou aucune réponse ICMP | — |
| Batterie (uniquement sur batterie) | < 20% | < 10% |
| Uptime | > 30 jours | — |
| Événements Système/Application (dernière heure, Erreur/Critique, 100 lus au maximum) | > 5 | > 20 |

Précisions sur ce qui est mesuré :

- **La fréquence CPU** est la fréquence nominale × le ratio du compteur de performance (`Win32_PerfFormattedData_Counters_ProcessorInformation`) : le turbo s'affiche donc au-dessus de 100%. Si la classe du compteur est indisponible, la ligne est informative et non notée.
- **La température** vient des zones thermiques ACPI, qui ne correspondent pas forcément au processeur ; la ligne le précise. Les valeurs aberrantes sont ignorées.
- **La santé du stockage** est l'état de santé fourni par Windows, **pas** une analyse SMART complète.
- **Les composants absents ou non mesurables** (pas de batterie, pas de capteur thermique, pas de pagefile, pas de passerelle par défaut) sont affichés à titre informatif (`---`) et **non notés**. Un composant essentiel qui existe mais ne peut pas être lu (charge CPU, RAM, disque, journal d'événements…) est `UNKNOWN`.

**Modèle de score (0–100, commun à la console, au HTML et au JSON) :** on part de 100 ; contrôles de santé : `CRITICAL` −15, `MEDIUM` −5, `UNKNOWN` −2 ; étapes de maintenance : `ERROR` −10, `WARN` −3, `UNKNOWN` −4 ; `SKIP` ne coûte rien. L'état général est `CRITICAL` si un contrôle de santé est critique ou si le score est inférieur à 60 ; `MEDIUM` si quoi que ce soit n'est pas `OK` (contrôle medium/inconnu, ou étape en `WARN`/`ERROR`/`UNKNOWN`) ou si le score est inférieur à 90 ; sinon `GOOD`. Le modèle est aussi écrit dans le rapport JSON (`Health.Model`). Les deux lignes de génération des rapports (`HTML report`, `JSON report`) sont exclues partout des compteurs et du score.

---

## Les phases

Le panneau d'informations système s'affiche en premier et n'est pas numéroté. La console compte ensuite jusqu'à cinq étapes numérotées (`Step X / 5` ; moins quand une phase est ignorée par un paramètre `-Skip*`).

<details>
<summary><strong>0 · Informations système (bannière style fastfetch)</strong></summary>

Affiche un panneau complet : OS/build, machine/BIOS, uptime, CPU (modèle, architecture, cœurs, fréquence de base, cache, virtualisation, charge), GPU(s) (dédié/intégré, VRAM, résolution, pilote — la VRAM est lue dans la valeur de registre 64 bits `HardwareInformation.qwMemorySize`, car `Win32_VideoController.AdapterRAM` est plafonné à 4 Go), RAM (total, utilisée, taille des barrettes, type, vitesse, fabricant), stockage (par lettre de lecteur : espace, **type de disque détecté, bus et confiance**, santé, système de fichiers, action d'optimisation prévue), réseau (cartes physiques actives, IP).
</details>

<details>
<summary><strong>1 · Diagnostic de santé</strong></summary>

~19 contrôles indépendants sur une machine type : CPU (charge + fréquence), zones thermiques, RAM (utilisation + pagefile), chaque volume fixe (espace libre), chaque disque physique (santé du stockage), chaque GPU, chaque carte réseau physique active + ping passerelle, batterie (si présente), uptime système, journal d'événements (erreurs/critiques de la dernière heure). Se termine par un encart "Component Health" (le score global est calculé à la fin pour toutes les étapes).
</details>

<details>
<summary><strong>2 · Nettoyage système</strong></summary>

TEMP utilisateur, TEMP système (`%SystemRoot%\Temp`), Prefetch (fichiers `.pf` **de plus de 30 jours** uniquement — le dossier lui-même n'est jamais supprimé), cache Windows Update (`SoftwareDistribution\Download`), cache des miniatures/icônes (`thumbcache_*.db`/`iconcache_*.db`), cache Internet (`INetCache`), logs CBS (`.log`/`.cab` **de plus de 30 jours** uniquement, pour garder les logs récents disponibles au diagnostic DISM/SFC), purge du cache DNS, vidage de la corbeille.

L'espace rapporté est l'espace **réellement libéré** : les fichiers sont supprimés un par un et seuls les octets des fichiers effectivement supprimés sont comptés ; les fichiers en cours d'utilisation sont ignorés et comptés à part (`0 MB really freed (1 files); 5 in use, skipped`). La corbeille est comptée avant/après. Un chemin de nettoyage n'est jamais construit à partir d'un chemin vide ou racine.
</details>

<details>
<summary><strong>3 · Réparation système (DISM / SFC / BCD)</strong></summary>

Enchaînement (DISM toujours avant SFC) :

1. **Pré-contrôles** : redémarrage en attente (`CBS\RebootPending`, `WindowsUpdate\RebootRequired`, `PendingFileRenameOperations`), espace libre sur le volume système, état du service `TrustedInstaller`, autre DISM déjà en cours (dans ce cas les étapes de réparation sont ignorées avec une raison explicite).
2. `DISM /CheckHealth`. Si une corruption est signalée → **`ScanHealth` est ignoré** (`SKIP` explicite, « CheckHealth already reported corruption ») et `RestoreHealth` est lancé directement. Si le résultat est sain **ou indéterminé**, `ScanHealth` est lancé — un CheckHealth indéterminé n'est jamais traité comme sain.
3. `DISM /ScanHealth` (si nécessaire). Corruption trouvée → `RestoreHealth`.
4. `DISM /RestoreHealth`, puis un **`CheckHealth` de vérification** : l'étape n'est `OK` que si le magasin est vérifié sain ; sinon elle est `WARN`/`ERROR`. Les échecs sont associés à une action suivante suggérée (source introuvable, WSUS/Windows Update injoignable, espace disque insuffisant…) écrite dans le rapport — jamais lancée automatiquement.
5. `SFC /scannow` (ignoré si une opération DISM est toujours en cours).
6. Contrôle de la configuration de démarrage (`bcdedit /enum`) : indique que le magasin BCD est lisible et que `{bootmgr}` et un chargeur courant (`winload`) sont présents. Cela ne prouve **pas** que la machine démarrera.

Chaque commande s'exécute avec sa sortie redirigée vers des fichiers temporaires (code de sortie fiable, pas de surprise de pipeline/encodage), un journal DISM dédié (`/LogPath`) et un délai maximal (CheckHealth 15 min, ScanHealth 60 min, RestoreHealth 90 min, SFC 60 min). En cas de dépassement le processus n'est **pas tué** : le résultat est `ERROR` et les étapes suivantes sont ignorées.

Correspondance des statuts :

| Verdict | Statut affiché |
|---|---|
| DISM sain | `OK` |
| DISM réparable | `WARN`, puis RestoreHealth |
| DISM non réparable / commande en échec / délai dépassé | `ERROR` |
| DISM indéterminé (aucun message reconnaissable) | `UNKNOWN` |
| RestoreHealth réussi **et** vérifié sain | `OK` |
| RestoreHealth réussi mais corruption toujours signalée | `ERROR` |
| SFC aucune violation | `OK` |
| SFC fichiers réparés | `WARN` (relancer pour confirmer) |
| SFC fichiers corrompus non réparés / impossible à exécuter / échec | `ERROR` |
| SFC réparation en attente (redémarrage requis) / sortie non reconnue | `UNKNOWN` |

Un code de sortie « redémarrage requis » (3010) est un succès, jamais un `ERROR`. Voir la section technique ci-dessous.
</details>

<details>
<summary><strong>4 · Optimisation disques</strong></summary>

Pour chaque volume avec une lettre de lecteur et une vraie taille : le disque physique est identifié, puis la bonne opération est choisie — ou aucune. Voir [Détection et optimisation des disques](#détection-et-optimisation-des-disques). Puis un **nettoyage du magasin de composants** distinct (`DISM /StartComponentCleanup`, jamais `/ResetBase`) : le résultat repose sur le code de sortie DISM et son message de succès ; son effet n'est pas mesuré (voir [Dépannage](#dépannage)).
</details>

<details>
<summary><strong>5 · Génération des rapports</strong></summary>

Rapport HTML unique contenant : bandeau d'état général avec le score, cartes de synthèse (opérations/succès/warnings/erreurs/ignorés/inconnus + répartition santé + durée), panneau "System Information", panneau "Health Diagnostics", tableau "Storage Classification & Optimization Decision" (chaque décision avec ses preuves), tableau "DISM / SFC Details", et tableau complet "Operations Detail" groupé par section. Toutes les valeurs dynamiques sont échappées en HTML et le rapport fonctionne hors ligne. Le rapport JSON est écrit juste après — voir [Rapports générés](#rapports-générés).
</details>

---

## Notes techniques : détection DISM/SFC et décodage de sortie

**1. Détection positive, jamais « absence d'un mot d'erreur ».** La v7.3.2 traitait toute sortie DISM ne contenant pas `repairable` comme « pas de corruption », ne contrôlait jamais le code de sortie, et son motif matchait aussi *« not repairable »*. Désormais :

- `CheckHealth`/`ScanHealth` produisent l'un de cinq états : `Healthy`, `Repairable`, `NonRepairable`, `Failed` (erreur de commande, délai dépassé), `Unknown` (impossible à déterminer). `Unknown` et `Failed` ne sont jamais affichés `OK`.
- L'état sain exige le message positif (*« No component store corruption detected »* / équivalent français) **et** un code de sortie de succès.
- *« Not repairable »* est testé avant *« repairable »*.
- Codes de sortie : `0` succès ; `3010` succès avec redémarrage requis ; `87`, `740`, `1722`/`1726` et des HRESULT comme `0x800f081f` (source introuvable), `0x800f0906`, `0x800f0954` (WSUS/Windows Update injoignable), `0x80070070` (espace disque insuffisant) sont associés à un message et une action suggérée. Quelques correspondances HRESULT sont marquées *indicative* dans le code (`0x800f0950`, `0x800f0902`, `0x800f0922`) et sont à confirmer lors d'un vrai échec.
- SFC a sept issues (voir le tableau de correspondance ci-dessus). Le cas par défaut est désormais `UNKNOWN` — la v7.3.2 retombait sur `OK` (« Verification completed »).
- Si le texte DISM ne peut pas être interprété, `Repair-WindowsImage -Online -CheckHealth` (`ImageHealthState`, indépendant de la langue) sert de contrôle croisé **uniquement pour ce cas** (appliqué au premier `CheckHealth`).

**Quelles chaînes sont confirmées.** Seuls les messages *sains* ont été confirmés sur une vraie sortie française (DISM : *« Aucun endommagement du magasin de composants n'a été détecté »* ; SFC : *« …n'a trouvé aucune violation d'intégrité »*). Les messages corrompu/réparable/non réparable/réparé/en attente sont des motifs tolérants (français et anglais) **pas encore observés** sur un vrai système corrompu. Si un message n'est pas reconnu, l'étape est `UNKNOWN` — jamais `OK` — et le texte figure dans le log.

**2. Décodage de la sortie.** `sfc.exe` écrit en **UTF-16LE** (un octet nul après chaque caractère). La v7.3.2 le décodait avec la page de codes OEM puis supprimait les octets nuls, ce qui produisait un français déformé (`é` → `Ú`, `'` → deux espaces) — la détection ne fonctionnait que par chance. Les octets bruts sont désormais décodés correctement : UTF-16LE (BOM ou proportion d'octets nuls) → UTF-8 strict → page de codes OEM. `ConvertTo-CleanOutput` (suppression des octets nuls/caractères de contrôle) est conservée en seconde ligne de défense, et les barres de progression (séparées par `\r`) sont regroupées pour que les logs restent lisibles.

**3. Exécution fiable.** Les commandes passent par `Start-Process` avec des fichiers de sortie redirigés, donc le code de sortie est fiable (y compris l'astuce `.Handle` de Windows PowerShell 5.1), et le journal DISM est écrit dans `dism_<horodatage>.log`. Dans chaque étape `$ErrorActionPreference` vaut `Stop` : le `SilentlyContinue` global de la v7.3.2 faisait passer presque tous les échecs pour des `OK`.

---

## Détection et optimisation des disques

**La classification est faite une fois par disque physique** (mise en cache) et renvoie un objet — pas une chaîne — affiché dans la console, écrit dans le log, le rapport HTML et le rapport JSON, pour que chaque décision soit vérifiable :

`Type` (`NVMe-SSD`, `SATA-SSD`, `HDD`, `SCM`, `USB-SSD`, `USB-HDD`, `USB-Flash`, `RAID/Virtuel`, `Unknown`), `Confidence` (`High`/`Medium`/`Low`), `Evidence` (ce que chaque source a conclu), `BusType`, indicateurs externe/amovible, prise en charge de TRIM, `Action` (`ReTrim`/`Defrag`/`Skip`) et `Reason`.

**Sources, de la plus à la moins fiable :**

1. Association native `Get-Disk → Get-PhysicalDisk`. Si elle ne renvoie rien, un repli associe le disque physique par `DeviceId` **uniquement si le numéro de série ou le nom le confirme** (et jamais si les numéros de série diffèrent) ; sinon `MediaType`/`SpindleSpeed` sont ignorés.
2. `BusType` (NVMe → jamais rotatif ; USB, RAID, Storage Spaces, Virtual, File Backed Virtual, iSCSI, SD/MMC… sont traités explicitement).
3. `MediaType` (`Unspecified` signifie **aucune information**, pas « HDD »).
4. `SpindleSpeed` : `0` = non rotatif ; une valeur positive différente de `4294967295` (`0xFFFFFFFF`) = rotatif ; `0xFFFFFFFF`/vide = **aucune information** (la v7.3.2 le classait en HDD).
5. Propriétés de stockage Windows interrogées via `IOCTL_STORAGE_QUERY_PROPERTY` (seek penalty et prise en charge de TRIM) — ce que Windows utilise lui-même ; aucun droit administrateur nécessaire pour la requête.
6. Le nom du modèle n'est **jamais** utilise pour décider ; il peut seulement abaisser la confiance quand il contredit la décision.

Des sources qui se contredisent abaissent la confiance et le volume est ignoré. La sortie texte de `defrag` n'est plus analysée.

**Matrice de décision :**

| Cas | Action |
|---|---|
| SSD NVMe ou SATA interne, NTFS, déverrouillé, TRIM non signalé comme non pris en charge | `ReTrim` |
| HDD interne, NTFS, ≥ 15% d'espace libre, au moins une source rotative faisant autorité (`MediaType`, `SpindleSpeed` ou seek penalty) et aucune source contradictoire (confiance `Medium` ou `High`) | `Defrag` (vous êtes prévenu avant le lancement — cela peut être très long) |
| SSD externe | `ReTrim` **uniquement si** TRIM est détecté, sinon `Skip` |
| HDD externe | `Defrag` **uniquement avec `-AllowExternalDefrag`**, confiance **High** et un volume fixe NTFS ; sinon `Skip` |
| Clé USB / carte SD / support amovible | `Skip` |
| RAID / Intel RST, Storage Spaces, VHD/VHDX, disque de VM | `Skip` (le support physique ne peut pas être résolu de façon fiable) |
| SCM | `Skip` |
| `Unknown` ou confiance `Low` | `Skip` — **jamais** un `Optimize-Volume` à l'aveugle |
| CD/DVD, disque RAM, volume BitLocker verrouillé, ReFS, FAT32/exFAT, volume en lecture seule | `Skip` |
| HDD avec moins de 15% d'espace libre | `Skip` (la défragmentation Windows serait incomplète ; seuil à vérifier) |

Un `Skip` est un statut `SKIP` avec sa raison — pas une erreur, et il ne baisse pas le score. Quand TRIM est désactivé globalement (`fsutil behavior query DisableDeleteNotify`, lu comme valeur numérique car le texte est localisé), les volumes SSD reçoivent un `WARN` au lieu d'un faux « TRIM completed ». Chaque appel à `Optimize-Volume` s'exécute avec remontée des erreurs, sa durée est mesurée, et le succès n'est annoncé que si l'opération s'est vraiment terminée. L'état de la tâche planifiée Windows `ScheduledDefrag` est affiché à titre informatif uniquement.

---

## Prérequis

- Windows 11 (le script cible `dism`, `sfc`, `bcdedit`, `fsutil`, ainsi que les cmdlets `Storage`/`NetAdapter`/`NetTCPIP` livrées avec Windows 11).
- Windows PowerShell 5.1 (intégré à Windows, la cible validée) ou PowerShell 7+ (voir [Statut de validation](#statut-de-validation)). Lancé depuis PowerShell 7, le script se relance avec le même hôte lors de l'auto-élévation.
- Droits administrateur (le script s'auto-élève via une invite UAC s'il est lancé depuis une session non élevée ; refuser l'invite termine le script avec le code de sortie `1`).
- `dism.exe`, `sfc.exe`, `bcdedit.exe`, `fsutil.exe`, `ipconfig.exe` dans le dossier système.
- Si le script est signé numériquement (recommandé en `-ExecutionPolicy AllSigned`/`RemoteSigned`) : le certificat de signature doit être approuvé sur la machine cible. Toute modification invalide la signature.

---

## Premier lancement (pas à pas)

1. Copier `SpicyCheck.ps1` sur la machine cible.

2. Ouvrir PowerShell (l'élévation n'est pas nécessaire pour le lancer — le script s'auto-élève lui-même via une invite UAC).

   Puis se placer dans le dossier qui contient le script (adapter le chemin ; garder les guillemets s'il contient des espaces) :

   ```powershell
   cd "$HOME\Downloads"
   ```

3. **Débloquer le script** s'il a été téléchargé depuis Internet. Windows marque les fichiers téléchargés, et la politique d'exécution de PowerShell (`RemoteSigned`, par exemple) refuse de lancer un script marqué. Depuis le dossier du script :

   ```powershell
   Unblock-File .\SpicyCheck.ps1
   ```

   Si PowerShell indique plutôt que l'exécution de scripts est désactivée sur ce système (la politique par défaut de Windows est `Restricted`), autoriser d'abord les scripts pour le compte courant (la modification ne s'applique qu'à ce compte, pas à toute la machine) :

   ```powershell
   Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
   ```

   Toujours bloqué ? Voir le [guide pas à pas](https://github.com/NephVx2/Script-blocked-Look-at-this/blob/main/README_POWERSHELL_FRENCH.md).

4. Lancer d'abord le self-test — aucune modification système :

   ```powershell
   .\SpicyCheck.ps1 -SelfTest
   ```

   Exécute plus de 100 assertions internes : binaires requis présents **et réellement exécutés** (`dism /?`, `bcdedit /enum`, `fsutil`), cmdlets et classes CIM interrogeables, la requête native sur les disques compile et répond, dossier de rapports accessible en écriture, session élevée, plus des tests unitaires de la logique de décision sur des échantillons français et anglais (DISM, SFC, décodage de sortie, matrice de classification des disques, plan d'optimisation, score, échappement HTML, sérialisation JSON). Les résultats sont aussi écrits dans `selftest_<horodatage>.json`. Code de sortie `0` = tout passe, `1` = au moins un échec.

5. Lancer le run complet :

   ```powershell
   .\SpicyCheck.ps1
   ```

   Suivre en direct la progression à travers les étapes (`Step X / 5`) dans la console, avec le détail coloré de chaque opération. La phase de réparation est la plus longue : sur la machine de référence un run complet dure environ 5 minutes (ScanHealth ≈ 3 min, SFC ≈ 2 min) ; un RestoreHealth, s'il est nécessaire, peut être beaucoup plus long et reste souvent à 20% ou 62,3% pendant un moment — c'est normal.

6. À la fin, la console affiche le "Maintenance Summary" (état général et score, statut du run, compteurs, durée), puis un tableau détaillé de toutes les opérations et les chemins des rapports.

7. Le script demande `Open the HTML report now? (Y/N)` — répondre `Y` ouvre directement le rapport HTML généré. Cette question (et la pause finale) n'apparaît qu'en session interactive, jamais avec `-Silent`.

8. Pour des runs automatisés ou répétés, utiliser `-Silent` (voir ci-dessous) et consulter ensuite le rapport JSON/HTML.

---

## Paramètres en ligne de commande

| Paramètre | Description |
|---|---|
| `-SkipCleanup` | Ignore la phase de nettoyage. Une ligne `SKIP` est enregistrée. |
| `-SkipRepair` | Ignore la phase de réparation (DISM/SFC/BCD). Une ligne `SKIP` est enregistrée. |
| `-SkipOptimization` | Ignore la phase d'optimisation (TRIM/défragmentation/nettoyage du magasin de composants). Une ligne `SKIP` est enregistrée. |
| `-Silent` | Désactive tout affichage console **et toute invite interactive**. Les rapports sont générés normalement (JSON compris) — pensé pour une tâche planifiée. |
| `-AllowExternalDefrag` | **Nouveau en v7.3.3.** Autorise la défragmentation d'un disque dur USB externe, uniquement s'il est identifié comme rotatif avec une confiance `High` (volume NTFS fixe). Sans ce paramètre, les disques externes ne sont jamais défragmentés. |
| `-ExportJSON` | **Obsolète, sans effet.** Accepté pour que les lanceurs, tâches planifiées et l'auto-élévation existants continuent de fonctionner : le rapport JSON est désormais **toujours** écrit. |
| `-SelfTest` | Exécute la batterie de tests internes puis quitte, écrit `selftest_<horodatage>.json`, et ne modifie rien sur le système. Code de sortie `0`/`1`. |

**Codes de sortie d'un run normal :** `0` = terminé, `1` = terminé avec au moins une `ERROR` (ou un rapport qui n'a pas pu être écrit), `2` = interrompu par une erreur fatale.

**Exemples :**

```powershell
.\SpicyCheck.ps1 -SelfTest
.\SpicyCheck.ps1
.\SpicyCheck.ps1 -Silent
.\SpicyCheck.ps1 -SkipRepair -SkipOptimization
.\SpicyCheck.ps1 -AllowExternalDefrag
```

---

## Rapports générés

Chaque run réel (hors `-SelfTest`) écrit dans :

```
%USERPROFILE%\Desktop\Maintenance_Reports\SpicyCheck\
```

Si ce dossier n'est pas accessible en écriture, le script bascule sur `%TEMP%\SpicyCheck_Reports` et le signale dans le résumé console, le rapport HTML et le rapport JSON (`Notes`). Tous les fichiers d'un même run partagent le même horodatage (le début du run).

| Fichier | Contenu |
|---|---|
| `report_<horodatage>.html` | Tableau de bord complet (voir phase 5). Fonctionne hors ligne. |
| `report_<horodatage>.json` | **Toujours produit.** Rapport structuré complet (voir ci-dessous). |
| `maintenance_<horodatage>.log` | Journal texte brut horodaté de chaque opération, y compris la sortie nettoyée de DISM/SFC et les preuves de chaque décision disque — utile pour le diagnostic après-coup. |
| `dism_<horodatage>.log` | Journal DISM dédié (`/LogPath`). |
| `selftest_<horodatage>.json` | Uniquement avec `-SelfTest`. |

En cas d'erreur fatale non gérée, un fichier `MAINTENANCE_ERROR.txt` est également écrit sur le Bureau.

**Le rapport JSON** est écrit même avec `-Skip*`, avec `-Silent`, si le rapport HTML échoue, et après une erreur fatale ou un Ctrl+C (il est alors partiel, avec `Status = "Aborted"` et les résultats collectés ainsi que l'erreur). C'est un objet racine unique, en UTF-8 **sans BOM** sous Windows PowerShell 5.1 comme sous 7, écrit dans un fichier temporaire puis renommé (jamais de fichier tronqué) et relu avec `ConvertFrom-Json` par vérification :

| Champ | Contenu |
|---|---|
| `SchemaVersion`, `Script` | Version du schéma ; nom et version du script |
| `Status`, `Partial` | `Completed` / `CompletedWithErrors` / `Aborted` |
| `StartedAt`, `EndedAt`, `DurationSeconds` | Dates ISO 8601 et durée |
| `Host`, `Parameters` | Machine, version/édition de PowerShell, version/build/langue de Windows ; paramètres reçus (`ExportJSON` signalé comme obsolète) |
| `SystemInfo` | Panneau d'informations système |
| `Health` | `Score`, `Label`, `Model`, compteurs composants/étapes, chaque contrôle de santé |
| `Counts` | Total / OK / WARN / ERROR / SKIP / UNKNOWN (mêmes chiffres que la console et le HTML) |
| `Results` | Chaque étape : opération, statut, détail, section, heure, données complémentaires |
| `Volumes`, `Disks`, `GlobalTrim` | Volumes avec leur plan d'optimisation ; classification complète de chaque disque physique (type, confiance, preuves, bus, TRIM, action, raison, notes de collecte) |
| `Dism`, `Sfc` | État, code de sortie, HRESULT, secondes, raison et action suivante suggérée par étape DISM, résultat SFC, état DISM final |
| `Files`, `Reports`, `Notes`, `Error` | Chemins du log/HTML/JSON/log DISM, statut des rapports, notes (dossier de repli, ScheduledDefrag…), détails de l'erreur fatale en cas d'abandon |

---

## Déploiement multi-machines

1. **Distribuer** le fichier `.ps1` vers chaque machine cible.

2. **Approuver le certificat de signature** si une politique d'exécution stricte est en place (`-ExecutionPolicy AllSigned`/`RemoteSigned`).

3. **Exécuter `-SelfTest` en premier** sur chaque machine pour confirmer que le script lui-même est intact et que les prérequis (binaires, cmdlets, classes CIM) sont disponibles. Une assertion en échec pointe vers quelque chose de précis qui manque.

4. **Planifier via le Planificateur de tâches Windows** avec `-Silent` et la case **Exécuter avec les autorisations maximales** cochée. Une tâche planifiée s'exécute sans session interactive, donc l'invite UAC d'auto-élévation du script n'a rien ou nulle part où s'afficher — la tâche elle-même doit déjà être configurée pour s'exécuter élevée :

   | Champ | Valeur |
   |---|---|
   | Programme/script | `pwsh.exe` (ou `powershell.exe`) |
   | Arguments | `-NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\SpicyCheck.ps1" -Silent` |
   | Exécuter avec les autorisations maximales | Oui |

   Le **Résultat de la dernière exécution** de la tâche reflétera désormais le résultat (`0` / `1` / `2`, voir les codes de sortie).

5. Les rapports et logs sont **propres à chaque machine**, écrits localement sur le Bureau de l'utilisateur exécutant la tâche — aucune donnée n'est centralisée automatiquement. Le rapport JSON est conçu pour cela : collecter les `report_*.json` avec vos propres outils (partage réseau, envoi de logs) pour une vue consolidée sur un parc.

6. La détection bilingue DISM/SFC couvre le français et l'anglais ; si le parc inclut des machines dans une **troisième langue**, vérifier avec un run réel et l'examen du `.log` que les messages DISM/SFC de cette langue sont bien reconnus avant de généraliser le déploiement. Une sortie non reconnue est rapportée `UNKNOWN`, jamais `OK`.

---

## Dépannage

<details>
<summary><strong>PowerShell indique que le script est bloqué, « n'est pas signé numériquement », ou que l'exécution de scripts est désactivée</strong></summary>

Deux mécanismes entrent en jeu, et le correctif dépend du message :

- **« n'est pas signé numériquement »** (`is not digitally signed` sur un Windows en anglais, avec `RemoteSigned`) : Windows a marqué le fichier comme téléchargé. Lancer `Unblock-File .\SpicyCheck.ps1` (ou cocher **Débloquer** dans les Propriétés du fichier). Si le script vient d'un `.zip`, débloquer le `.zip` avant de l'extraire.
- **« l'exécution de scripts est désactivée sur ce système »** (`running scripts is disabled on this system`) : la politique d'exécution est `Restricted`. Lancer `Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned`, puis débloquer le fichier comme ci-dessus.
- **Rien ne marche** : `Get-ExecutionPolicy -List` indique si une stratégie de groupe impose le réglage (`MachinePolicy` ou `UserPolicy` différent de `Undefined`) — seul l'administrateur de la machine peut la changer.

Le [guide pas à pas](https://github.com/NephVx2/Script-blocked-Look-at-this/blob/main/README_POWERSHELL_FRENCH.md) détaille tout cela, avec en plus les avertissements SmartScreen/Defender et un lancement ponctuel avec `-ExecutionPolicy Bypass`.
</details>

<details>
<summary><strong>Le script ne démarre pas du tout</strong></summary>

Le script s'auto-élève : une invite UAC doit apparaître automatiquement s'il est lancé depuis une session non élevée. Si vous la refusez, le script affiche un message et se termine avec le code de sortie `1`. Dans un contexte non interactif (tâche planifiée, session distante sans bureau), l'invite UAC n'a nulle part où s'afficher ; vérifier que la tâche/session elle-même est déjà configurée pour s'exécuter élevée (voir [Déploiement multi-machines](#déploiement-multi-machines)). Le script doit être lancé depuis un fichier `.ps1` enregistré — le coller dans une console ne permet pas l'auto-élévation.
</details>

<details>
<summary><strong>Le rapport HTML ne correspond pas à la console ou au JSON</strong></summary>

Ne devrait pas arriver : la console, le HTML et le JSON lisent le même score et les mêmes compteurs (`Health.Score`, `Counts`). Si un écart est observé, comparer le `.log` du run avec les rapports et le signaler — c'est probablement une régression.
</details>

<details>
<summary><strong>Une étape DISM est <code>UNKNOWN</code>, ou une corruption semble manquée</strong></summary>

`UNKNOWN` signifie que la commande s'est exécutée mais que son résultat n'a pas pu être interprété (sortie tronquée, ou message non couvert par les motifs). Ouvrir les lignes `DISM CheckHealth :` / `DISM ScanHealth :` dans `maintenance_<horodatage>.log` (et `dism_<horodatage>.log`) pour voir le texte exact et le code de sortie, et vérifier si le message est dans une autre langue que le français ou l'anglais. Merci de signaler le texte exact pour que le motif puisse être ajouté. Voir [Notes techniques](#notes-techniques--détection-dismsfc-et-décodage-de-sortie).
</details>

<details>
<summary><strong>SFC est <code>UNKNOWN</code> au lieu d'un statut précis</strong></summary>

Même logique : aucune des issues connues n'a matché (aucune violation / réparé / non réparé / impossible à exécuter / réparation en attente). Inspecter les lignes `SFC` du `.log` (décodées depuis l'UTF-16LE) pour voir le texte exact. S'il indique qu'une réparation est en attente, redémarrer Windows puis relancer SFC.
</details>

<details>
<summary><strong>Un volume affiche <code>SKIP</code> dans l'étape d'optimisation</strong></summary>

C'est attendu et ce n'est pas une erreur : lire la raison dans la console, dans le tableau "Storage Classification" du HTML, ou dans `Volumes[].Plan.Reason` / `Disks[].Evidence` du JSON. Raisons typiques : support amovible, ReFS/FAT32, volume BitLocker verrouillé, HDD externe sans `-AllowExternalDefrag`, SSD externe sans TRIM détecté, disque virtuel/RAID, ou confiance inférieure au niveau requis. À noter : la requête IOCTL de seek penalty n'est pas prise en charge par tous les ponts USB ; les preuves reposent alors sur les autres sources.
</details>

<details>
<summary><strong>« Component store cleanup » annonce un succès mais rien ne semble libéré</strong></summary>

L'étape est `OK` quand DISM renvoie le code de sortie `0` et son message de succès ; l'espace libéré n'est **pas mesuré**. Sur la machine de référence, `StartComponentCleanup` se termine en environ une seconde et `AnalyzeComponentStore` signalait encore 2 packages récupérables ensuite. Pour vérifier l'effet réel, lancer `dism /Online /Cleanup-Image /AnalyzeComponentStore` (cette analyse a pris environ 7 minutes sur cette machine, c'est pourquoi elle n'est plus lancée automatiquement) et comparer le « Nombre de packages récupérables » et la date de nettoyage.
</details>

<details>
<summary><strong>RestoreHealth semble bloqué</strong></summary>

DISM reste souvent longtemps à 20% ou 62,3%. Le script attend jusqu'à 90 minutes sans tuer le processus ; en cas de dépassement il enregistre une `ERROR` et ignore les étapes suivantes pour que deux opérations de maintenance ne se chevauchent jamais.
</details>

<details>
<summary><strong>-SelfTest signale un échec</strong></summary>

Lire directement le nom de l'assertion en échec dans la console, le `.log` ou `selftest_<horodatage>.json` — il pointe vers une fonction, un binaire ou une cmdlet manquante précise, ou une décision erronée, pas vers l'état de santé réel de la machine.
</details>

---

## Statut de validation

Validé sur une machine réelle : Windows 11 Famille 26200 (français), Windows PowerShell 5.1.26100, ASUS GL753VD avec deux SSD SATA internes, un SSD USB externe et un disque dur USB externe — runs complets, runs `-SkipRepair`, `-SelfTest`, sur un système **sain**. Un run complet a aussi été validé sous **PowerShell 7.7.0 (Core)** sur la même machine.

**Pas encore observé sur une vraie sortie :** états DISM réparable / non réparable et un vrai `RestoreHealth` ; messages SFC « réparé », « non réparé » et « réparation en attente » ; défragmentation d'un disque dur (interne ou avec `-AllowExternalDefrag`) ; un SSD externe sans TRIM ; disques RAID / Storage Spaces / VHDX / carte SD ; une troisième langue de Windows. Les motifs et règles pour ces cas sont écrits pour être sûrs (non reconnu → `UNKNOWN`, disque douteux → `Skip`) mais sont non testés sur du matériel réel.

---

<sub>SpicyCheck — maintenance Windows 11 en une commande, diagnostic de santé à score pondéré unique, réparation DISM/SFC/BCD à détection positive, identification des disques avant TRIM/défragmentation, rapport JSON systématique, self-test intégré.</sub>
