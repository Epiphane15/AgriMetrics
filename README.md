# AgriMetrics Android

Application Flutter pour le producteur du MVP AgriMetrics, phase 1.

## Fonctions mobiles

- Connexion par téléphone et OTP, confirmation du profil préchargé, consentement et demande d’accès à l’ICAT.
- Accueil, récoltes, ventes, charges, investissements et résultat de campagne.
- Refus d’une vente au-delà du stock disponible; conversion des sacs avec les valeurs de démonstration visibles dans l’écran.
- Enregistrement local chiffré AES-GCM dans le Keystore Android, file d’envoi avec clé d’idempotence et reprise périodique.
- Déverrouillage Android par biométrie, avec code de l’appareil en repli quand Android le permet.
- Bilan PDF enregistré dans Téléchargements et partageable depuis Android 10.

## Direction visuelle Stitch

Le parcours producteur reprend la palette Agri-Growth du projet Stitch : vert primaire `#004B44`, vert secondaire `#76BC21`, bleu profond `#002D40` et fond neutre `#F8F9F5`. La navigation mobile suit les cinq libellés de la maquette : Accueil, Production, Ventes, Rentabilité et Profil. La saisie des charges reste accessible depuis les actions rapides de l’accueil, conformément au périmètre fonctionnel.

## Contrat d’API attendu par le client mobile

Configure `AGRIMETRICS_API_URL` sans slash final. Les routes utilisées actuellement sont :

| Méthode | Route | Corps / réponse attendue |
| --- | --- | --- |
| GET | `/health` | HTTP 2xx lorsque l’API accepte les requêtes |
| POST | `/auth/otp/request` | `{ "phone": "+228..." }` |
| POST | `/auth/otp/verify` | `{ "phone": "+228...", "code": "..." }`; réponse `{ "access_token": "...", "profile": { ... } }` |
| POST | `/auth/access-requests` | téléphone, prénom, nom, localité et filière; réponse HTTP 2xx |
| POST | `/mobile/sync` | une déclaration JSON par requête, avec l’en-tête `Idempotency-Key`; HTTP 2xx confirme son acceptation |

Les requêtes déclarations portent un bearer token si `/auth/otp/verify` en renvoie un. Le serveur doit appliquer les droits, rattacher campagne et producteur, valider les dates, et dédupliquer les clés d’idempotence. Ce contrat doit être aligné sur l’OpenAPI du backend avant la recette intégrée.

Sans `AGRIMETRICS_API_URL`, l’application reste en mode local de démonstration et l’OTP accepté est `123456`. Aucune déclaration n’est marquée synchronisée dans ce mode.

## Lancer en développement

```powershell
flutter pub get
flutter run --dart-define=AGRIMETRICS_API_URL=https://api.example.tg
```

## Construire l’APK de recette signé

La signature de release lit les secrets depuis l’environnement et ne les écrit pas dans le dépôt. Fournir le keystore de l’équipe, son alias et ses mots de passe :

```powershell
# À exécuter une seule fois, dans un emplacement privé hors du dépôt :
keytool -genkeypair -v -keystore C:\secrets\agrimetrics-upload.jks -alias agrimetrics -keyalg RSA -keysize 2048 -validity 10000

$env:AGRIMETRICS_KEYSTORE = 'C:\chemin-prive\agrimetrics-upload.jks'
$env:AGRIMETRICS_KEY_ALIAS = 'agrimetrics'
$env:AGRIMETRICS_STORE_PASSWORD = '...'
$env:AGRIMETRICS_KEY_PASSWORD = '...'
flutter build apk --release --dart-define=AGRIMETRICS_API_URL=https://api.example.tg
```

L’APK est produit dans `build/app/outputs/flutter-apk/app-release.apk`. Ne pas publier un APK construit sans ces variables : la clé de debug n’est pas utilisée pour signer le build release.

## Dépendances de mise en production

Le dépôt ne contient pas le backend ni son contrat OpenAPI. Avant le déploiement, l’équipe doit fournir l’URL HTTPS et aligner les routes/réponses ci-dessus; elle doit aussi fournir les poids de sacs, référentiels, règles de campagne, et keystore de recette. Les données fictives et la route API supposée ne remplacent pas ces éléments.
