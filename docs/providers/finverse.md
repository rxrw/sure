# Finverse bank sync for Hong Kong

Self-hosted Sure can link Hong Kong deposit accounts through the [Finverse Data API](https://docs.finverse.com/). Sure reads posted transactions and balances for the deposit accounts you link. Finverse Live access may have connection quotas and charges.

1. In Finverse **API settings**, add `https://<sure-host>/finverse_items/callback` to **Redirect URIs**. Use your normal HTTPS Sure address and keep the URL identical in the configuration.
2. Configure these environment variables for both the Sure web and worker. Store the secret in your deployment's secret manager. Active Record encryption must be configured.
   - `FINVERSE_CLIENT_ID`
   - `FINVERSE_CLIENT_SECRET`
   - `FINVERSE_REDIRECT_URI`
3. Apply the Finverse database migration and start both services on the same release.
4. In Sure **Settings → Bank sync → Finverse**, select **Connect a Hong Kong bank**. Approve access in Finverse Link. Finverse retrieves the accounts after authorization completes. Sure checks for up to two minutes, then shows the reported deposits for mapping to same-currency Sure accounts. Create an unlinked deposit account in Sure first if needed.
5. Choose a first transaction date after any transactions already recorded in that account. If a later manual entry overlaps a bank entry, that account's sync reports an error and its changes roll back. Review the matching records before proceeding.

Sure's normal sync reads data Finverse has collected. It skips unchanged bank snapshots and rechecks the previous 14 days when a newer snapshot is available. Use **Recheck transaction history** to read from the original start date. Finverse Link offers automatic bank refresh when the institution supports it. Use **Reauthorize bank** when the bank consent expires, and **Disconnect** to revoke Finverse access while keeping posted entries in Sure.
