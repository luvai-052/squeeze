# Squeeze server

Counts active Macs, shows usage, and offers updates to every copy of Squeeze. It's a Cloudflare Worker with a D1 database at **https://squeeze-api.luvai.dev**. Nothing here runs on your Mac.

## Push an update

1. Release the new version on GitHub as usual, and wait for the build to attach `Squeeze.zip`.
2. Sign it, upload it and push it to everyone:
   ```bash
   node server/release.mjs push v1.7.0
   ```

To look at it first, use `upload` instead of `push`. Then open https://squeeze-api.luvai.dev, sign in with any name and the admin password, and press **Push to everyone…**.

Macs with an older version find it within about 5 hours, or shortly after Squeeze is opened. People see a small card and choose when to update. **Stop offering it…** withdraws an update from Macs that haven't installed it. To fix a bad version, push a newer one: Squeeze never goes back to an older version.

Only versions that include the updater can receive updates. 1.5.0 and earlier must be updated by hand once.

## Keys

`~/.config/squeeze-release` on the release Mac holds:

- `release-key.pem` signs updates. **Back it up.** Without it you can't update the apps already installed. It's never uploaded, so someone who gets into the server still can't send out an app.
- `admin-password` opens the page. To copy it: `pbcopy < ~/.config/squeeze-release/admin-password`. To change it, edit the file, then run `wrangler secret put ADMIN_TOKEN < ~/.config/squeeze-release/admin-password` in this folder.

## What is counted

Each check sends the Squeeze version, macOS version, chip type, and whether it's the Mac's first check ever and of the day, week and month. There is no ID. Totals of file types, actions, failures and space saved are sent once a day, only if the person agreed. The server stores daily totals only. IP addresses are used for rate limiting and never stored by the server. The counts are close, not exact: reinstalling with fresh settings counts as a new Mac.

## Change the server

```bash
cd server
wrangler d1 migrations apply DB --remote   # only after adding a migration
wrangler deploy
```
