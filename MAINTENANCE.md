# Mettre à jour ma version de FineTune

Guide pour ma version personnelle (branche `ele-main`). Rien n'oblige à mettre à jour : ma version continue de marcher telle quelle.

> **Ne jamais installer une mise à jour proposée par FineTune.** Elle installe la version officielle : mes ajouts disparaissent et les noms donnés aux appareils sont effacés.

## Est-ce que ça vaut le coup ?

Lire les [nouveautés officielles](https://github.com/ronitsingh10/FineTune/releases). Oui si la version :

- apporte une fonction qui m'intéresse ;
- corrige un bug qui me gêne ;
- répare un problème apparu après une mise à jour de macOS.

Sinon, sauter la version. Attendre trop longtemps augmente seulement le risque de conflits.

## Comment c'est organisé

- `upstream` : le dépôt de l'auteur, en lecture seule.
- `origin` : mon fork.
- `main` : la copie du code officiel. Ne jamais y commiter.
- `ele-main` : ma version, le code officiel avec mes commits posés par-dessus. Toutes mes fonctionnalités y sont fusionnées.
- `feat/xxx`, `fix/xxx` : une branche par fonctionnalité.

Mettre à jour, c'est reposer mes commits sur le nouveau code officiel (`rebase`). On le fait sur une branche `temp`, supprimée à la fin : `ele-main` ne bouge que si tout marche.

## Le plus simple

Ouvrir une conversation avec Claude dans ce dossier et écrire :

> La version X est sortie, mets ma version à jour en suivant MAINTENANCE.md.

Il me reste à accepter les autorisations de macOS, essayer mes appareils et pousser.

## La procédure

Remplacer `1.10.0` par la nouvelle version, partout.

### 1. Vérifier et sauvegarder

`git status` doit indiquer qu'il n'y a rien à commiter.

```bash
git switch ele-main
git status
git tag avant-1.10.0
```

Copier l'app et les réglages en dehors de `build/`, que `scripts/build-dmg.sh` efface :

```bash
mkdir -p ~/FineTune-sauvegardes/avant-1.10.0
ditto /Applications/FineTune.app ~/FineTune-sauvegardes/avant-1.10.0/FineTune.app
cp ~/Library/Application\ Support/FineTune/settings.json ~/FineTune-sauvegardes/avant-1.10.0/
```

### 2. Récupérer le code officiel

```bash
git fetch upstream --tags
git switch main
git merge --ff-only v1.10.0
```

Si la dernière commande refuse, `main` n'est plus une copie exacte de l'officiel : s'arrêter et chercher pourquoi.

### 3. Reposer mes commits

```bash
git switch -c temp ele-main
git rebase main
```

En cas de conflit, Git s'arrête sur le commit concerné :

1. `git status` donne les fichiers à corriger. Le plus probable est `AudioEngine.swift`.
2. Corriger chaque fichier en gardant la nouveauté officielle **et** mon ajout.
3. `git add <fichier>`, puis `git rebase --continue`.

Si l'auteur a intégré une de mes fonctions, garder sa version : `git rebase --skip` retire mon commit, devenu inutile. Vérifier d'abord que c'est bien la même fonction.

Pour abandonner, à n'importe quel moment avant l'étape 8, `ele-main` n'ayant pas bougé :

```bash
git rebase --abort   # seulement si le rebase est en cours
git switch ele-main
git branch -D temp
```

### 4. Tester

```bash
./scripts/tests-sans-app.zsh
```

Ne pas lancer les tests depuis Xcode : ils ouvrent l'app avec les vrais réglages.

### 5. Compiler

```bash
VERSION=1.10.0
BUILD=$(git show upstream/main:appcast.xml | grep -B5 -A5 "<sparkle:shortVersionString>$VERSION<" | sed -n 's|.*<sparkle:version>\(.*\)</sparkle:version>.*|\1|p' | head -1)
echo "Version $VERSION, build $BUILD"
```

Le numéro de build doit s'afficher. Ensuite :

```bash
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild build \
  -project FineTune.xcodeproj -scheme FineTune -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/DerivedData \
  MARKETING_VERSION=$VERSION CURRENT_PROJECT_VERSION=$BUILD \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO
```

La fin doit afficher `BUILD SUCCEEDED`. L'app est dans `build/DerivedData/Build/Products/Release/`.

### 6. Installer

1. Quitter FineTune. Ne jamais faire tourner deux versions en même temps.
2. Glisser la nouvelle `FineTune.app` dans Applications, puis **Remplacer**.
3. L'ouvrir et accepter les autorisations (audio, contrôle de Musique).
4. Si les touches de volume ne répondent plus : Réglages Système > Confidentialité et sécurité > Accessibilité, retirer FineTune et l'ajouter à nouveau.

### 7. Essayer pour de vrai

- [ ] Les noms Home et Bose sont toujours là.
- [ ] Les apps épinglées aussi.
- [ ] Une vidéo sur le Bose n'a pas de décalage entre le son et l'image.
- [ ] Musique sur Home, Bose éteint : la musique continue.
- [ ] Musique sur Home, Home coupé, Bose connecté : la musique passe sur le Bose.
- [ ] Le dernier appareil coupé : la musique s'arrête.

### 8. Terminer

Seulement si tout marche. Mettre à jour le numéro de version au début du `README.md` et commiter sur `temp`. Puis placer `ele-main` sur `temp` et supprimer `temp` :

```bash
git switch ele-main
git reset --hard temp
git branch -d temp
```

Ne pas utiliser `git merge` ici : le rebase a recréé mes commits, une fusion les mettrait donc en double.

Enfin, pousser :

```bash
git push origin main
git push --force-with-lease origin ele-main
```

`--force-with-lease` est nécessaire car le rebase réécrit mes commits. L'utiliser **uniquement** sur `ele-main`, jamais sur `main`.

## Revenir en arrière

L'app : quitter FineTune, puis remettre les copies.

```bash
ditto ~/FineTune-sauvegardes/avant-1.10.0/FineTune.app ~/Desktop/FineTune.app
cp ~/FineTune-sauvegardes/avant-1.10.0/settings.json ~/Library/Application\ Support/FineTune/
```

Glisser ensuite `FineTune.app` du Bureau dans Applications.

Le code (efface tout ce qui n'est pas commité) :

```bash
git switch ele-main
git reset --hard avant-1.10.0
```
