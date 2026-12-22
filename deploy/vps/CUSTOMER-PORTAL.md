# PN-CAM customer portal (initial release)

The customer portal is served by the existing admin container at `/portal`. It uses the same SQLite database as the VPN account manager and does not change the VLESS gateway, WARP network namespace, or VPN account schema.

## Telegram Login setup

1. Create or select the PN-CAM Telegram bot with [@BotFather](https://t.me/BotFather).
2. Open the bot's **Login Widget** setup and register both:
   - The portal origin: `https://YOUR_DOMAIN`
   - The exact callback URL: `https://YOUR_DOMAIN/api/auth/telegram/callback`
3. Copy the Client ID and Client Secret shown by BotFather.
4. Add these values to `deploy/vps/.env`:

   ```dotenv
   TELEGRAM_CLIENT_ID=YOUR_BOT_CLIENT_ID
   TELEGRAM_CLIENT_SECRET=YOUR_BOT_CLIENT_SECRET
   TELEGRAM_REDIRECT_URL=https://YOUR_DOMAIN/api/auth/telegram/callback
   ```

5. Recreate only the admin service so Docker passes the new environment values and rebuilds the portal:

   ```sh
   cd /opt/pncam-vps/deploy/vps
   docker compose up -d --build --no-deps admin
   docker compose logs --tail 80 admin
   ```

6. Open `https://YOUR_DOMAIN/portal`.

The login uses Telegram's OpenID Connect Authorization Code flow with PKCE, a one-time state, a nonce, server-side token exchange, and server-side signature/claim validation against Telegram's JWKS. The requested scopes are `openid profile`; the portal does **not** request a phone number or permission to message the user. Keep the client secret only in the VPS `.env`; never put it in browser code or commit it.

## Customer registration and assigning VPN accounts

- Public self-registration: a person who completes Telegram login gets a customer record automatically.
- Admin-created customer: an admin can pre-create a customer and assign an existing VPN account using the customer's Telegram numeric ID (the OIDC `sub` claim).
- First login by a pre-created customer updates the placeholder with the verified Telegram profile.
- Each existing VPN UUID can be assigned to only one customer.

Use the existing admin login endpoint to obtain the admin bearer token, then call the customer-link endpoint:

```sh
curl -X POST "https://YOUR_DOMAIN/api/customer/link" \
  -H "Authorization: Bearer YOUR_ADMIN_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"telegramId":"123456789","uuid":"YOUR-EXISTING-VLESS-UUID"}'
```

The customer can see only account rows linked to their own customer ID:

- `GET /api/customer/me`
- `GET /api/customer/accounts`
- `POST /api/customer/logout`

Customer sessions use a separate HttpOnly, Secure, SameSite=Lax cookie and a separate database table. They are not admin bearer tokens. The admin-link endpoint still requires the existing admin bearer token.

## Not included yet

This is the login and account-ownership foundation. ABA PayWay checkout/webhooks, paid subscription creation/renewal, automatic provisioning, device self-service, and customer-side VLESS QR/config downloads are not enabled in this first stage. No VPN account is automatically created or charged for by this release.
