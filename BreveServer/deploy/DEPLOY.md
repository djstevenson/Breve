# Deploying the Breve server to the Linode

**Where things run:**
- The server runs in Docker, as the image GitHub Actions builds (`ghcr.io/djstevenson/breve-server`).
- Postgres 18 and Nginx run natively on the host.
- Everything for Breve lives in `/srv/breve`.

| File here | On the Linode |
| --- | --- |
| `docker-compose.yml` | `/srv/breve/docker-compose.yml` |
| `env.example` | `/srv/breve/.env` (root only, `chmod 600`) |
| `backup.sh` | `/srv/breve/backup.sh` (`chmod 700`) |
| `breve.cron` | `/etc/cron.d/breve` |
| `nginx/breve.ytfc.com.conf` | `/etc/nginx/sites-available/breve.ytfc.com` |

Copy the files over with `scp`, or clone the repo on the Linode.

## 1. Prerequisites
- **DNS:** `breve.ytfc.com` points at the Linode.
- **Docker:** install it and the compose plugin:
  ```
  sudo apt install docker.io docker-compose-v2
  ```
- **rclone,** for the backups:
  ```
  sudo apt install rclone
  ```
- **Port 8080 is free:** `ss -ltn | grep ':8080 '` prints nothing.

## 2. The database
Breve gets its own role and database in the existing Postgres. The role owns the database,
since from Postgres 15 only the owner can create tables in `public`.

1. Make a password. Use a hex one, because it goes in a URL:
   ```
   openssl rand -hex 24
   ```
2. Create the role and the database:
   ```
   sudo -u postgres psql -c "CREATE ROLE breve LOGIN PASSWORD '<password>'"
   sudo -u postgres createdb --owner breve breve
   ```

Ubuntu's default `pg_hba.conf` already allows password logins over `127.0.0.1`.

## 3. /srv/breve
1. Create the folders:
   ```
   sudo install -d -m 755 /srv/breve
   sudo install -d -o 10001 -g 10001 -m 750 /srv/breve/blobs   # the image's breve user
   sudo install -d -m 700 /srv/breve/backups
   ```
2. Copy `docker-compose.yml` and `backup.sh` into `/srv/breve`. Make the script executable:
   ```
   sudo chmod 700 /srv/breve/backup.sh
   ```
3. Create the settings file:
   ```
   sudo cp env.example /srv/breve/.env && sudo chmod 600 /srv/breve/.env
   sudo nano /srv/breve/.env      # put the password into DATABASE_URL
   ```

## 4. Start the server
```
cd /srv/breve
sudo docker compose pull
sudo docker compose run --rm server migrate --yes
sudo docker compose up -d
sudo docker compose logs -f server      # "Server started on http://127.0.0.1:8080"
```
`curl -i http://127.0.0.1:8080/v1/info` should answer 401, because it has no token.

## 5. Nginx and HTTPS
1. Install the site:
   ```
   sudo cp nginx/breve.ytfc.com.conf /etc/nginx/sites-available/breve.ytfc.com
   sudo ln -s /etc/nginx/sites-available/breve.ytfc.com /etc/nginx/sites-enabled/
   sudo nginx -t && sudo systemctl reload nginx
   ```
2. Add HTTPS, and the redirect from http to https:
   ```
   sudo certbot --nginx -d breve.ytfc.com
   ```
3. Check it: `curl -i https://breve.ytfc.com/v1/info` should answer 401.

## 6. Devices
Add each Mac:
```
sudo docker compose run --rm server devices add "Work Mac"
```
This prints the token **once**. On that Mac:
1. Go to Breve › Settings › Sync and choose Breve Server.
2. Enter `https://breve.ytfc.com` and the token.
3. Click Test Connection, then Apply, then Relaunch.

The other commands are `devices list` and `devices revoke <id>`. Revoke a lost Mac's device
straight away.

## 7. Backups to Object Storage
1. In Linode Cloud Manager, create a **private** bucket, for example `breve-backups`. Note its
   region's endpoint, for example `gb-lon-1.linodeobjects.com`.
2. Create an access key with read/write access to **that bucket only**.
3. Set up rclone as root. Start the line with a space, so the secret stays out of the shell
   history:
   ```
    sudo rclone config create linode s3 provider=Other \
      endpoint=<region>.linodeobjects.com acl=private no_check_bucket=true \
      access_key_id=<key> secret_access_key=<secret>
   sudo rclone lsd linode:breve-backups      # should list nothing, with no error
   ```
4. Install the schedule:
   ```
   sudo cp breve.cron /etc/cron.d/breve
   ```
   - **Backup:** nightly at 03:30. It dumps the database (14 days kept on the Linode, 30 in the
     bucket) and copies the attachments.
   - **Tombstone purge:** monthly.
5. Run the backup once by hand, then check the log and the bucket:
   ```
   sudo /srv/breve/backup.sh
   sudo rclone ls linode:breve-backups
   ```
   - **Logs:** `/var/log/breve-backup.log` and `/var/log/breve-purge.log`.
   - **If pg_dump complains about the server version:** install the matching
     `postgresql-client-18`.

## 8. Updating
A push to `main` (for now, to `feature/sync-server`) that changes the server builds a new
image in about 12 minutes. Then:
```
cd /srv/breve
sudo docker compose pull && sudo docker compose up -d
sudo docker compose run --rm server migrate --yes    # harmless if nothing's new
```
After `feature/sync-server` is merged, set `BREVE_TAG=latest` in `.env`.

## Restoring
1. Stop the server:
   ```
   cd /srv/breve && sudo docker compose stop server
   ```
2. If the dumps on the Linode are gone, fetch them from the bucket:
   ```
   sudo rclone copy linode:breve-backups/db /srv/breve/backups/db
   ```
3. Recreate the database from a dump:
   ```
   sudo -u postgres dropdb breve
   sudo -u postgres createdb --owner breve breve
   sudo -u postgres pg_restore --dbname breve --no-owner --role breve /srv/breve/backups/db/breve-<stamp>.dump
   ```
   Then make every Mac start afresh. Move the change sequence well past anything a Mac has
   seen, and mark everything before it as purged:
   ```
   sudo -u postgres psql breve -c "SELECT setval('change_seq', (SELECT last_value FROM change_seq) + 1000000)" \
     -c "UPDATE server_state SET purged_through_seq = (SELECT last_value FROM change_seq)"
   ```
   This step matters. Without it, a Mac whose cursor is ahead of the restored database would
   silently skip the changes that reuse those seqs.
4. Restore the attachments:
   ```
   sudo rclone copy linode:breve-backups/blobs /srv/breve/blobs
   sudo chown -R 10001:10001 /srv/breve/blobs
   ```
5. Start the server again:
   ```
   sudo docker compose start server
   ```

After a restore, each Mac's next pull gets 410 Gone, and it merges with a fresh snapshot (the
same path as a first sync).
- Notes in the snapshot win; a Mac's differing text is kept as a "(conflict)" revision.
- Each Mac's outbox then sends its pending changes.
- Changes the server lost, and that no Mac still has pending, come back the next time those
  records are edited.
