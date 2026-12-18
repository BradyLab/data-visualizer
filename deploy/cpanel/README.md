# Deploying on a cPanel/WHM server (AlmaLinux 9)

cPanel's Apache owns ports 80 and 443 and does the HTTPS (AutoSSL). The Docker stack runs beside it: Caddy listens on 127.0.0.1:8080 in plain
HTTP, and Apache proxies the domain to it. Visitors -> Apache (TLS) -> Caddy (frontend files, routing) -> backend / Shiny / Postgres.
Everything is switched on by variables in `.env` (see the end of `.env.prod.example`); the compose file is the same as on any other server.
Run the commands as root. Wherever a command shows `<user>` or `<domain>`, type your real cPanel user name or domain there, without the angle
brackets (the shell reads `<` as "read from a file" and fails with errors such as "/home/: Is a directory").

## 1. Domain in cPanel
1. Create the host name (e.g. `data.example.org`) as a subdomain or addon domain of a cPanel account; its DNS A record must point at this server.
2. In WHM > Manage AutoSSL (or the account's SSL/TLS Status), run AutoSSL for it so Apache has a certificate. Note the account's user name (`<user>`).
3. If WHM > ModSecurity is on, disable it for this domain (WHM > ModSecurity Tools > Domains): its default request-body limit (about 13 MB) breaks uploads.

## 2. Install Docker
    dnf install -y dnf-plugins-core
    dnf config-manager --add-repo https://download.docker.com/linux/rhel/docker-ce.repo
    dnf install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
    systemctl enable --now docker
    docker run --rm hello-world
cPanel's nightly package updates (WHM > Update Preferences > Operating System Package Updates: Automatic) then keep Docker patched too. Kernel updates
still need a reboot: check `needs-restarting -r` now and then, or reboot in a quiet hour.
(`/tmp` being `noexec` does not matter: image builds run inside Docker.)

## 3. Get the code and configure it
    git clone https://github.com/BradyLab/data-visualizer /opt/data-visualizer && cd /opt/data-visualizer
    cp .env.prod.example .env
Fill in `.env` as described in the file, plus these (15 GB server: leave room for cPanel's own services, about 2 GB):

    DOMAIN=data.example.org
    WEB_HTTP_PUBLISH=127.0.0.1:8080
    WEB_HTTPS_PUBLISH=127.0.0.1:8443
    SITE_ADDRESS=http://data.example.org
    TRUSTED_PROXIES=private_ranges
    TRUST_PROXY=2
    PREPROCESS_MODE=auto
    PREPROCESS_MEM_LIMIT=6g
    SHINY_MEM_LIMIT=3g
    SHINY_DUCKDB_MEMORY_LIMIT=1g
    DATA_DIR=/home/<user>/dv-data          # inside the cPanel account, so cPanel backups include it (step 6)

    mkdir -p /home/<user>/dv-data && chown 1000:1000 /home/<user>/dv-data
    docker compose -f docker-compose.prod.yml up -d --build      # or set IMAGE_PREFIX and run `docker compose ... pull` first
    curl -s -H "Host: data.example.org" http://127.0.0.1:8080/health   # answers through Caddy (it only answers for its own host name)

## 4. Point Apache at it
Only the HTTPS vhost proxies to the app; the HTTP one just redirects to HTTPS (the include tells the app the visitor used HTTPS, which would be
false on port 80).

    d=/etc/apache2/conf.d/userdata/ssl/2_4/<user>/<domain>; mkdir -p "$d"; cp deploy/cpanel/apache-proxy.conf "$d/dv.conf"
    /scripts/ensure_vhost_includes --user=<user>     # checks the config and rebuilds httpd.conf
    systemctl restart httpd                          # (or: /scripts/restartsrv_httpd)

Then turn on "Force HTTPS Redirect" for the domain (cPanel > Domains), so http:// goes to https://.
The folder names must be the cPanel user from `grep <domain> /etc/userdomains`, and the domain exactly as cPanel lists it.
Open https://data.example.org. If it shows the cPanel default page or a 503, check `curl -s -H "Host: <domain>" http://127.0.0.1:8080/health` first (the stack),
then `tail /var/log/apache2/error_log` (the proxy).
To test from the server itself, connect to the address the domain's vhost listens on (`httpd -S | grep <domain>`; behind NAT it is a private
address such as 10.0.2.15, NOT 127.0.0.1, which is the server host name's vhost): `curl -skI --resolve <domain>:443:<that address> https://<domain>/health`.
The visitor address check: log in wrongly a few times from two networks; the backend log (`docker compose -f docker-compose.prod.yml logs backend`)
must show each visitor's own address, not 172.x. If it shows 172.x for everybody, TRUST_PROXY or TRUSTED_PROXIES is not set.

## 5. First admin and nightly updates
- First administrator (the development seeders do not run in production). Once the site opens, create one ADMIN with a temporary password:

      cd /opt/data-visualizer
      docker compose -f docker-compose.prod.yml exec -e ADMIN_EMAIL=you@example.org -e ADMIN_NAME="Your Name" backend npm run admin:create

  It prints the password once: copy it, log in, and the app asks for a new one. Running it again changes nothing, so a lost password is not
  recovered this way: use "Forgot password?" on the login page (needs the SMTP settings), or delete the user row in Postgres and run the command again.
  Everyone else is invited from the app by this admin.
- Nightly image updates: the timer in `deploy/` (see the header of `data-visualizer-update.service`); nothing changes for cPanel.

## 6. Backups
cPanel backs up each account's home folder, but not Docker volumes. So `DATA_DIR` (inside the home folder) is covered, and Postgres, which lives in
a Docker volume, is not. The fix is a nightly dump of the database into the home folder.

1. Create the cron file `/etc/cron.d/dv-db-dump` (replace `<user>`; copy the whole block, including both `EOF` lines). The line inside is a cron
   schedule, not a command: pasted into the shell on its own it fails with "30: command not found". It keeps one dump per weekday, so the last
   seven nights are kept. The quoted `'EOF'` stops the shell expanding `$(date ...)`, and `\%` is needed because `%` is special in cron files:

       cat > /etc/cron.d/dv-db-dump <<'EOF'
       30 1 * * * root umask 077; cd /opt/data-visualizer && docker compose -f docker-compose.prod.yml exec -T postgres pg_dump -U postgres data_visualizer | gzip > /home/<user>/dv-data/db-$(date +\%a).sql.gz && chmod 600 /home/<user>/dv-data/db-$(date +\%a).sql.gz
       EOF
       chmod 644 /etc/cron.d/dv-db-dump
       systemctl is-active crond

   Try it once now without waiting for 01:30: run the same command without the `30 1 * * * root` part, then `gunzip -t` the file it wrote.

   `umask 077` and the `chmod 600` make the dump readable by root only. It contains password hashes, and root is who runs the cPanel backup.
   The `chmod` matters because `>` keeps the permissions of a file it overwrites, and the same seven file names are reused every week.

2. Skip the Parquet files, which can be rebuilt from the `.rds` files and would only make the backups bigger:

       echo "dv-data/parquet" >> /home/<user>/cpbackup-exclude.conf

3. In WHM > Backup > Backup Configuration, check three things:
   - The backup starts after 01:30, or it will contain the previous night's dump.
   - This account is selected for backup.
   - A remote destination is set (WHM > Backup > Additional Destinations: SFTP, S3, Backblaze B2, ...). A destination on this same server is lost along with the server.

4. Restore test (do it once, before relying on it). Load a dump into a scratch database:

       cd /opt/data-visualizer
       docker compose -f docker-compose.prod.yml exec -T postgres createdb -U postgres scratch
       gunzip -c /home/<user>/dv-data/db-$(date +%a).sql.gz | docker compose -f docker-compose.prod.yml exec -T postgres psql -U postgres -d scratch
       docker compose -f docker-compose.prod.yml exec -T postgres dropdb -U postgres scratch

5. Restoring for real (the database is lost or damaged). The dump holds only the data, so the database is emptied and recreated first. This
   replaces everything in it with the state of the dump. Pick the file to restore (`ls -lh /home/<user>/dv-data/db-*.sql.gz`; one per weekday):

       cd /opt/data-visualizer
       docker compose -f docker-compose.prod.yml stop backend shiny
       docker compose -f docker-compose.prod.yml exec -T postgres dropdb -U postgres --force data_visualizer
       docker compose -f docker-compose.prod.yml exec -T postgres createdb -U postgres data_visualizer
       gunzip -c /home/<user>/dv-data/db-Mon.sql.gz | docker compose -f docker-compose.prod.yml exec -T postgres psql -U postgres -d data_visualizer
       docker compose -f docker-compose.prod.yml up -d

   `stop` keeps the app from writing while the database is replaced, and `up -d` starts it again. If the database is gone altogether, skip `dropdb`.
   Dumps hold only the database: uploaded `.rds` files come back from the cPanel backup of `dv-data`, and the Parquet files are rebuilt from them.

After a cPanel restore the files belong to the account's user again, so run `chown -R 1000:1000 /home/<user>/dv-data` and restart the stack.
