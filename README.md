# SuperTranslate

Sous-titres traduits en direct pour tout son joué sur un Mac : vidéo, appel, direct, podcast. L'app affiche les sous-titres par-dessus l'écran, garde le texte de la séance dans sa fenêtre et reste accessible depuis la barre de menus. Son interface est en français et en anglais : elle suit la langue du Mac, ou celle choisie dans Réglages › Langue.

## Installation

1. Téléchargez le `.dmg` de la [dernière version](https://github.com/The0px/SuperTranslate/releases/latest).
2. Glissez SuperTranslate dans Applications.
3. Au premier lancement, autorisez l'enregistrement de l'audio du système quand macOS le demande.

Il faut un Mac Apple Silicon sous macOS 26.4 ou plus récent. L'app se met ensuite à jour seule (menu SuperTranslate › « Rechercher les mises à jour… »).

## Moteurs

Chaque rôle se choisit dans Réglages › Moteurs.

| Rôle | Sur le Mac | En ligne |
|---|---|---|
| Transcription | Cohere Transcribe 2.0 Nano (par défaut), Cohere Transcribe 2.0, [TinyASR](https://github.com/dkaraush/tinyasr), reconnaissance vocale d'Apple | Voxtral Realtime (API Mistral) |
| Traduction et correction | Hy-MT3 1.8B (par défaut), LFM3-1.7B, traduction d'Apple | Modèles de texte Mistral (API) |

Les modèles locaux sont téléchargés depuis Hugging Face à la première utilisation et libérés de la mémoire quand ils ne servent pas. Avec les moteurs Mistral, le son ou le texte part sur les serveurs de Mistral ; la clé d'API est gardée dans le trousseau du Mac.

## Construire depuis les sources

Il faut Xcode 26.4 ou plus récent, [XcodeGen](https://github.com/yonaskolb/XcodeGen) et [Rust](https://rustup.rs) : la première compilation construit aussi la bibliothèque TinyASR (`scripts/tinyasr.sh`).

```bash
xcodegen generate
```

```bash
xcodebuild -project SuperTranslate.xcodeproj -scheme SuperTranslate -configuration Release -derivedDataPath build -skipMacroValidation -skipPackagePluginValidation build
```

L'app se trouve ensuite dans `build/Build/Products/Release/`. La cible `stbench` rejoue un fichier audio dans la même chaîne pour mesurer le retard et la qualité ; `stbench --compare liste.tsv --asr nano` (ou `full`, `tiny`) note un moteur sur des extraits dont le texte est connu, et `--live` mesure le délai entre un mot prononcé et son affichage.

## Publier une version

Pousser une étiquette `v1.2.0` lance le workflow `Release` : GitHub construit l'app, la signe, crée le `.dmg` et publie le flux de mises à jour. Il lui faut ces secrets du dépôt :

| Secret | Contenu |
|---|---|
| `DEVELOPER_ID_P12` | Certificat Developer ID Application exporté en `.p12`, encodé en base64 |
| `DEVELOPER_ID_P12_PASSWORD` | Mot de passe du `.p12` |
| `SPARKLE_PRIVATE_KEY` | Clé privée Sparkle qui signe les mises à jour |
| `APPLE_ID`, `APPLE_APP_PASSWORD`, `APPLE_TEAM_ID` | Facultatifs : notarisation par Apple |

En local, `scripts/release.sh` fait la même chose avec le certificat et la clé du trousseau. Avec `XCODE_TEAM`, Xcode signe et notarise par le compte développeur qui y est connecté :

```bash
SIGN_IDENTITY="Developer ID Application" XCODE_TEAM=VOTRE_EQUIPE VERSION=1.2.0 scripts/release.sh
```

Le fond du `.dmg` et l'icône de l'app sont dessinés par `swift scripts/art.swift`.
