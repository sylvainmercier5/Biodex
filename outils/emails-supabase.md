# E-mails de connexion BioDex (Supabase)

À coller dans Supabase › Authentication › Emails › Templates.
Chaque modèle contient le **code à 6 chiffres** (`{{ .Token }}`) et garde le lien en secours.

## 1. « Magic Link » (connexion à un compte existant)

Sujet : `Ton code BioDex : {{ .Token }}`

```html
<div style="font-family:Arial,sans-serif;max-width:480px;margin:auto;color:#1F2419">
  <h2 style="margin:0 0 12px">Ton code de connexion BioDex</h2>
  <p>Tape ce code dans l'appli :</p>
  <p style="font-size:32px;font-weight:bold;letter-spacing:8px;margin:16px 0">{{ .Token }}</p>
  <p style="color:#5C6152">Il est valable une heure. Si tu n'as rien demandé, ignore cet e-mail.</p>
  <p style="color:#5C6152;font-size:13px">Tu peux aussi <a href="{{ .ConfirmationURL }}">ouvrir ce lien</a> sur le téléphone où BioDex est installé.</p>
</div>
```

## 2. « Change Email Address » (protéger son compte, le cas le plus courant)

Sujet : `Ton code BioDex : {{ .Token }}`

```html
<div style="font-family:Arial,sans-serif;max-width:480px;margin:auto;color:#1F2419">
  <h2 style="margin:0 0 12px">Protège ton compte BioDex</h2>
  <p>Pour rattacher cette adresse à ton compte, tape ce code dans l'appli :</p>
  <p style="font-size:32px;font-weight:bold;letter-spacing:8px;margin:16px 0">{{ .Token }}</p>
  <p style="color:#5C6152">Il est valable une heure. Si tu n'as rien demandé, ignore cet e-mail.</p>
  <p style="color:#5C6152;font-size:13px">Tu peux aussi <a href="{{ .ConfirmationURL }}">ouvrir ce lien</a> sur le téléphone où BioDex est installé.</p>
</div>
```

## 3. « Confirm signup » (rare : nouveau compte sans identité invisible)

Sujet : `Ton code BioDex : {{ .Token }}`

Même texte que le modèle 1, avec le titre « Bienvenue dans BioDex ».

## Domaine d'envoi : larenardiere87.com (DNS chez Cloudflare)

1. Cloudflare › larenardiere87.com › Email › Email Routing : activer, et créer
   `biodex@larenardiere87.com` qui fait suivre vers ta boîte habituelle
   (Cloudflare ajoute lui-même ses enregistrements MX et SPF).
2. Brevo › Expéditeurs, domaines › Domaines › Ajouter `larenardiere87.com`.
   Brevo affiche 3 ou 4 enregistrements (code Brevo, 2 DKIM, DMARC) :
   les recopier un par un dans Cloudflare › DNS, en **DNS only** (nuage gris).
   S'il demande un SPF, l'ajouter dans l'enregistrement SPF existant au lieu d'en créer un second.
3. Brevo › Authentifier : tout doit passer au vert (quelques minutes à quelques heures).
4. Brevo › Expéditeurs › Ajouter `biodex@larenardiere87.com`, nom « BioDex ».

Ne PAS encore faire pointer l'appli vers le domaine : changer d'adresse vide la
collection locale de chaque téléphone (le stockage est lié à l'adresse). À faire
seulement après la v2.20, quand les collections sont sauvegardées en ligne.

## Réglages SMTP (Brevo)

Supabase › Authentication › Emails › SMTP Settings › Enable custom SMTP :

| Champ | Valeur |
|---|---|
| Sender email | biodex@larenardiere87.com |
| Sender name | BioDex |
| Host | smtp-relay.brevo.com |
| Port | 587 |
| Username | l'identifiant SMTP affiché par Brevo |
| Password | la clé SMTP Brevo (à coller soi-même, jamais dans une conversation) |

Puis Authentication › Rate Limits : passer « emails per hour » à 30 ou plus.
