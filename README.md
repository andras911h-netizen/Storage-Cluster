# Storage Cluster

Nextcloud on one **head** server, with storage pooled from several other servers
(using Garage). Reachable over Tailscale only.

> **No redundancy.** This works like RAID 0: losing one storage server's disk damages
> most large files. Keep copies of anything important somewhere else.

## Install
You need 64-bit Ubuntu, Debian or Arch Linux servers (Arch support is **EXPERIMENTAL**) and a Tailscale account. Docker and Tailscale
are installed if missing.

**0. Swap file** (optional, recommended for servers with 1 GB of memory)**

    sudo fallocate -l 1G /swapfile && sudo chmod 600 /swapfile && sudo mkswap /swapfile && sudo swapon /swapfile && echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab

**Stop Oracle Cloud Agent (optional, for Oracle Cloud servers)**

To free up some background resources, you can disable the Oracle Cloud Agent:

    sudo snap stop --disable oracle-cloud-agent

**1. On the head server**

    curl -fsSL https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/refs/heads/main/install.sh | sudo bash -s -- head

**2. On each storage server**, paste the line the head prints. If asked, sign in to the
same Tailscale account.

The head continues by itself once the first storage server joins, then shows the web
address and admin password. 

To see the password again, run on the head:

    sudo grep ADMIN_PASSWORD /opt/storage-cluster/.env

The first start can take more than 10 minutes on a small
server, so let it run.

**3. Disable key expiry** for every server, so none drops off Tailscale later.

- Log in to the [Tailscale admin console](https://console.tailscale.com/admin/machines).
- Find the server by name.
- Click the three-dot menu (...) next to it.
- Select **Disable key expiry**.

## Windows (EXPERIMENTAL)
Windows servers use **Docker Desktop** and the Tailscale already on the PC, and can share a
cluster with Linux servers.

1. Install [Tailscale](https://tailscale.com/download) and sign in.
2. Install Docker Desktop (`winget install Docker.DockerDesktop`), restart, and open it once.
   In its settings, turn on starting when you sign in.
3. Open **PowerShell as administrator** and run:

       iwr -UseBasicParsing https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/refs/heads/main/install-windows.ps1 -OutFile install-windows.ps1
       powershell -ExecutionPolicy Bypass -File .\install-windows.ps1 head

For a **storage server**, replace `head` with `node <secret> <head-address>`. A Windows head
prints the full command. From a Linux head, copy the end of its line, starting at `node`.

- The PC must stay on, awake and **signed in**.
- A storage server gives 35 GiB, or less to keep 10 GiB free on the Windows drive. To set a
  size, run `$env:CAP_GB=20` first.
- A Windows head keeps its files in `.storage-cluster` in your user folder. The commands
  below are mostly written for a Linux head.

## Options
Put these between `sudo` and `bash`:

- `TS_AUTHKEY=tskey-...` signs in to Tailscale without opening a link.
- `CAP_GB=20` sets the space a storage server gives, in GiB. The default is 35, or less
  if the disk has under 38 GiB free.
- `HTTP_PORT=9000` changes the web port (head, first install only).

The pool stops at 90% of its total size, so that no disk fills up completely.

## Use it
**PC (browser)**
- Install [Tailscale](https://tailscale.com/download) and sign in to the same account.
- Open `http://TAILSCALEIP:8080`, using the head server's Tailscale IP.
- Log in with the admin account that the head showed.

**Mobile**
- Install Tailscale from your app store and sign in to the same account.
- Install the Nextcloud app.
- Add the server `http://TAILSCALEIP:8080` and log in.


Deleted files use space until you also remove them from **Deleted files**.

## Public share links
Lets people without Tailscale open your share links over HTTPS on the head's public IP.
Login, settings and your own files stay reachable over Tailscale only.

1. In your cloud firewall (on Oracle, the security list), allow incoming TCP ports 80 and 443.
2. On the head:

       curl -fsSL https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/refs/heads/main/install.sh | sudo bash -s -- share

3. Create a share link as usual. Before sending it, replace `http://TAILSCALEIP:8080`
   with `https://PUBLICIP`.

Give links a password and an expiry date: anyone who has a link can open it.
To turn public sharing off, run the same command with `unshare`.

## Manage
- **Add a server:** run the same join line on it. Run the head command again to see the line.
- **Resize a server:** run the join line on it again, with `CAP_GB` for a set size.
- **Check the pool** (on the head): `sudo docker exec garage /garage status`
- **Back up the file index** (on the head, and keep the copies elsewhere):

      cd /opt/storage-cluster
      sudo docker compose exec -T db sh -c 'mariadb-dump -unextcloud -p"$MARIADB_PASSWORD" --single-transaction nextcloud' | sudo tee nextcloud-db.sql >/dev/null
      sudo docker compose cp app:/var/www/html/config/config.php config.php.bak
      sudo cat .env rpc_secret

## Move the head to a new server

This moves the database, accounts and settings. Your files stay on the storage servers.

Before you start:
- The old head works, and every storage server is online.
- The new server is fresh and on the same Tailscale account. Add swap first if it is small.
- **Send Files** (Taildrop) is enabled in Tailscale.

**1. On the NEW server.** It prints a command, then waits.

    curl -fsSL https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/refs/heads/main/install.sh | sudo bash -s -- move-in

**2. On the OLD head**, paste the printed command. It stops the old head and sends its
data to the new one.

**3. Open Nextcloud at the new server's address** and check your files.

- **Never run both heads at once.**
- **To go back:** shut down the new head, then run the head command on the old one.
  Files added after the move will not show there.
- **Clean up** once everything works, because these copies contain your passwords:
  `sudo rm /root/head-move.tar.gz` on the old head and `sudo rm -r /root/incoming` on
  the new one.

This needs a working old head. It cannot recover a head that has already died.

### From Linux to Windows
The same move, with a Windows PC as the new head. It was tested only with simulated Windows,
Docker and database, so keep the old server.

1. On the PC, install Tailscale and Docker Desktop (see the Windows section). Then, in
   **PowerShell as administrator**:

       iwr -UseBasicParsing https://raw.githubusercontent.com/andras911h-netizen/Storage-Cluster/refs/heads/main/install-windows.ps1 -OutFile install-windows.ps1
       powershell -ExecutionPolicy Bypass -File .\install-windows.ps1 move-in

2. Paste the printed command on the **old Linux head**.
3. Open Nextcloud at the PC's Tailscale address, with the same login.

Never run both heads at once. To go back, run `docker rm -f garage` on the PC and
`docker compose down` in `.storage-cluster`, then run the head command on the old server.
Once all works, delete `.storage-cluster\incoming`, which holds your passwords.

## Replace a storage server
Use this to move storage to another machine, for example from Linux to Windows. The new
server needs room for the old one's files.

1. Add the new server with the join line, and keep the old one on.
2. On the head, find the old server's ID, remove it, and look up the command that applies
   the change. On a Windows head, leave out `sudo`.

       sudo docker exec garage /garage status
       sudo docker exec garage /garage layout remove <OLD-ID>
       sudo docker exec garage /garage layout show

3. Run the `layout apply --version ...` command that `layout show` prints, again after
   `sudo docker exec garage /garage`.
4. **Wait.** Copying starts after about 10 minutes. Check with
   `sudo docker exec garage /garage stats -a` until every server **except the old one** shows
   `resync queue length: 0` and `blocks with resync errors: 0`.
5. Only then switch the old server off, and run the head command again to update the pool's
   size limit.

**Do not switch the old server off early.** `status` shows it as removed long before its
files have been copied, and they would be lost.

## Troubleshooting
Run `docker compose` commands on the head, from `/opt/storage-cluster`.

- **"no configuration file provided":** run `cd /opt/storage-cluster` first.
- **"Access through untrusted domain":** add the address you typed (no `http://` or port):

      sudo docker compose exec -u www-data app php occ config:system:set trusted_domains 10 --value=ADDRESS

- **Upload fails:** check that every server is healthy, then read the errors:

      sudo docker compose exec -T app sh -c 'grep "\"level\":3" data/nextcloud.log | tail -n 3 | cut -c1-1500'

- **A storage server shows as failed:** check that it is on and connected to Tailscale,
  then run `sudo docker restart garage` on it.
- **The very first install fails:** run `sudo docker compose down -v`, then the head
  command again. **Only on a new install with no files**, because this deletes the
  database, including every file name.

## Know this
- The join line contains the cluster secret. Never commit it to this repo.
- Never change or delete anything in `/var/lib/garage`.
- Plain HTTP is encrypted in transit by Tailscale, although the browser says "not secure".
