# Storage Cluster

Nextcloud on one **head** server, with storage pooled from several other servers
(using Garage). Reachable over Tailscale only.

## Install
Use 64-bit Ubuntu or Debian servers. Docker and Tailscale are installed if missing.

**1. On the head server**

    curl -fsSL https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/main/install.sh | sudo bash -s -- head

**2. On each storage server**, paste the line the head prints. If asked, sign in to the
same Tailscale account.

The head continues by itself once the first storage server joins, then shows the web
address and admin password.

**3. Overwrite trusted domains**

        cd /opt/storage-cluster
        sudo docker compose exec -u www-data app php occ config:system:set trusted_domains 10 --value=TAILSCALEIP

**4. swap file optional**

    sudo fallocate -l 1G /swapfile
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile
    sudo swapon /swapfile
    echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab

## Options
Put these between `sudo` and `bash`:

- `TS_AUTHKEY=tskey-...` signs in to Tailscale without opening a link.
- `CAP_GB=20` sets the space a storage server gives (default: up to 28, less on a small disk).
- `HTTP_PORT=9000` changes the web port (head, first install only).

## Later
- **Add a server:** run the same join line on it. Run the head command again to see the line.
- **Check the pool:** `sudo docker exec garage /garage status`
- **Back up the file index** (on the head, and keep the copies elsewhere):

      cd /opt/storage-cluster
      sudo docker compose exec -T db sh -c 'mariadb-dump -unextcloud -p"$MARIADB_PASSWORD" --single-transaction nextcloud' | sudo tee nextcloud-db.sql >/dev/null
      sudo docker compose cp app:/var/www/html/config/config.php config.php.bak
      sudo cat .env

## Know this
- **No redundancy.** Losing one storage server's disk will damage most large files.
  The backup above does not contain the files themselves.
- The join line contains the cluster secret. Never commit it to this repo.
- Plain HTTP is encrypted in transit by Tailscale, although the browser says "not secure".
