# Security hardening commands for the college server and print agents

Use this guide on the college Linux server and on each Raspberry Pi separately. The repository is [nec-cse-org/Achuppori](https://github.com/nec-cse-org/Achuppori). Keep it private. An organization owner or repository admin registers one read-only deploy key per device.
Run Steps 1–3 in Bash on the college server. Step 4 is for recovery. The only service reloaded is the shared Apache server. Coordinate with its administrator and keep a second SSH session open. The website, API, worker, database and print agents stay on their current releases. Step 5 is separate and runs on each Pi.
## 1. Check the existing college server
Use Bash on the server. Pause any scheduled deployment. These checks show paths and permissions without printing credentials.
```bash
sudo apache2ctl -t
sudo apache2ctl -S
sudo a2query -c achuppori-deny-sensitive
sudo stat -c '%U:%G %a %n' /opt/achuppori/source /opt/achuppori/source/.git
sudo readlink -e /var/www/html/nec.edu.in/achuppori/current
sudo readlink -e /opt/achuppori/current
sudo find /var/www/html/nec.edu.in/achuppori/releases -type l -print
sudo find /var/www/html/nec.edu.in/achuppori/releases \
  \( -name .git -o -name '.env*' -o -name '*.key' -o -name '*.pem' \
  -o -name '*.sql*' -o -name '*.bak' -o -name '*.sqlite*' \) -print
curl -fsS --max-time 10 http://127.0.0.1:8010/health
```
- Expect valid Apache syntax and healthy services. A missing or disabled deny rule is handled in Step 3.
- The checkout and its `.git` directory must belong to root. The public link must resolve under `/var/www/html/nec.edu.in/achuppori/releases/`. The backend link must resolve under `/opt/achuppori/releases/`.
- Stop for unexpected owners, links, private files, or an Apache alias serving source, keys, storage or backups. If evidence suggests disclosure, restrict access, preserve logs and rotate affected credentials with the administrator. Never send file contents to chat.
- The server checkout is used by root. If the installation instead relies on another account, do not apply the root-only permissions. Review the installed layout first.
## 2. Update the management command
The server needs read access to the private repository. If the deploy key or remote is missing, follow Steps 2 and 3B of the college server setup guide in Notion first. If the installed command lacks `self-update`, follow Steps 3B and 4 there to install the command, then return here before deploying anything.
```bash
sudo achuppori self-update
```
Compare the target commit with the reviewed commit on GitHub before accepting. Stop if the fetch fails, the checkout has local changes or the target is unexpected. This updates the checkout and command while the active release keeps running.
```bash
sudo achuppori help | grep 'achuppori harden'
```
Expect both `harden` and `harden-undo`. Review any local customizations to the existing Apache rule before replacing it.
## 3. Apply and verify without redeploying
```bash
sudo achuppori harden && sudo achuppori status
```
**Save the printed Backup path and Undo command.** The command takes the deployment lock and checks that the installed tool and Apache policy match the server’s Git revision. It saves the previous Apache rule, enabled state and checkout permissions under `/root/achuppori-policy.*`.
It restricts the checkout and its Git directory to root, enables the bundled rule, tests Apache syntax and reloads Apache. If activation fails, it attempts to restore the previous Apache settings and keeps the checkout private.
Check the API and worker health. A waiting commit count can include the Apache change because the running release has stayed the same. Skip `sudo achuppori update` and `sudo achuppori web` for this procedure.
### Verify the policy
```bash
sudo apache2ctl -t
sudo a2query -c achuppori-deny-sensitive
sudo stat -c '%U %a %n' /opt/achuppori/source /opt/achuppori/source/.git
sudo test -f /opt/achuppori/source/.git/config &&
sudo -u www-data sh -c 'if test -r /opt/achuppori/source/.git/config; then echo "STOP: checkout readable"; exit 1; else echo "Checkout inaccessible"; fi'
sudo systemctl is-active apache2
curl -fsS --max-time 10 http://127.0.0.1:8010/health
curl -fsS --max-time 15 https://nec.edu.in/achuppori/health
```
Expect an enabled policy, both directories owned by root with mode `700`, no checkout access for the Apache worker and healthy responses. Substitute the actual worker account if Apache uses another user. Check the normal website and other hosted college applications. A filesystem check alone cannot certify CDN or proxy behavior.
## 4. Roll back only if needed
If the new policy interrupts a hosted site, check whether automatic recovery already restored the previous rule. Otherwise run the **Undo** command printed in Step 3. If you saved only the backup path, use this alternative.
```bash
read -r -p 'Policy backup directory: ' saved
sudo achuppori harden-undo "$saved"
```
This restores the previous Apache rule and checkout permissions, which may allow broader local access. Repeat the checks in Step 3, skipping the harden command. Leave the application release and database in place.
## 5. Harden each Raspberry Pi
### Existing station without a restart
Run as the desktop account that owns the checkout. Record the current modes privately. The earlier SSH setup uses a device-specific deploy key. If the private key has another name, adjust the check accordingly.
```bash
cd "$HOME/achuppori" &&
git status --short --branch &&
stat -c '%U %a %n' .git print-agent/.env print-agent/storage print-agent/logs
systemctl show print-agent -p User -p WorkingDirectory
ss -ltn 'sport = :5001'
lpstat -o
```
Expect the service user to match the desktop user and the listener to be `127.0.0.1:5001`. For a nonlocal listener, isolate the station from untrusted networks and schedule the updated agent. Do not display the token or environment file.
```bash
(
  set -eu
  cd "$HOME/achuppori"
  for path in .git print-agent/.env print-agent/storage print-agent/logs; do
    [[ -O "$path" && ! -L "$path" ]] || { echo "Stop and inspect $path"; exit 1; }
  done
  chmod 700 .git print-agent/storage print-agent/logs
  chmod 600 print-agent/.env
  key="$HOME/.ssh/achuppori_deploy"
  if [[ -f "$key" && -O "$key" && ! -L "$key" ]]; then
    chmod 600 "$key"
  fi
)
```
These permission changes do not require restarting the station. Never use the server’s root ownership on the Pi. Keep the desktop account restricted to trusted operators. The updater runs privileged commands from this checkout, so review local modifications before using sudo.
### When the reviewed agent changes reach GitHub
The updated unit hides the desktop SSH directory from the service and creates files with a private permission mask. Production listens on loopback. Requests to the central server reject redirects. Configure the final HTTPS URL directly. A normal agent update restarts the agent briefly, with no server deployment.
1. Confirm that the reviewed version is on `main`. Check for local patches and resolve them with the maintainer first. Do not discard uncommitted printer fixes.
2. Wait for the station to be idle and `lpstat -o` to return no pending jobs.
3. Run the following block only after those checks.
```bash
sudo achuppori-agent update &&
achuppori-agent status
systemctl show print-agent -p UMask -p InaccessiblePaths
ss -ltn 'sport = :5001'
```
Expect `UMask=0077`, a hidden SSH directory, local port 5001 and a connected station after the first heartbeat. Verify the touchscreen and printer status in Admin. If an update fails, check `sudo systemctl status print-agent --no-pager` and review logs locally before retrying.
