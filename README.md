# Storage Cluster

Nextcloud on one **head** server, with storage pooled from several other servers
(using Garage). Reachable over Tailscale only.

## Install
Use 64-bit Ubuntu or Debian servers. Docker and Tailscale are installed if missing.

**0. swap file OPTIONAL**

    sudo fallocate -l 1G /swapfile
    sudo chmod 600 /swapfile
    sudo mkswap /swapfile
    sudo swapon /swapfile
    echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab

**1. On the head server**

    curl -fsSL https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/main/install.sh | sudo bash -s -- head

**2. On each storage server**, paste the line the head prints. If asked, sign in to the
same Tailscale account.

The head continues by itself once the first storage server joins, then shows the web
address and admin password.

**3. Remove key experation.**

- Log in to the [Tailscale Admin Console](https://console.tailscale.com/admin/machines).
- Find the device by name
- Click the three-dot menu (...) next to the device.
- Select Disable key expiry.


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

## Usuage on PC (Browser)
- Download [Tailscale](https://tailscale.com/download) and login to the same tailscale account
- search for http://TAILSCALEIP:8080
- Login via admin account provided by the head server

## Usuage on mobile
- Download Tailscale from your prefered appstore and login with the same tailscale account
- Download nextcloud from your prefered appstore
- add the server on login "http://TAILSCALEIP:8080"
- Login via admin account provided by the head server

## Know this
- **No redundancy.** Losing one storage server's disk will damage most large files.
  The backup above does not contain the files themselves. (RAID0 like)
- The join line contains the cluster secret. Never commit it to this repo.
- Plain HTTP is encrypted in transit by Tailscale, although the browser says "not secure".
