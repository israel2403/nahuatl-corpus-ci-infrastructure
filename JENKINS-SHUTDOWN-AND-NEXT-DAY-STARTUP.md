# Daily Ubuntu, Jenkins, and K3s staging startup and shutdown

Automation installed on `isra-server` on 2026-10-26. Run the commands below
from your local computer.

## Access from university or another city

The same commands work over Tailscale. Configure the `isra-server` SSH alias
to resolve to your host's Tailscale address. Both devices must be connected
to Tailscale, and the host must be powered on.

The browser address stays **http://127.0.0.1:18081** because the SSH tunnel
forwards it from your laptop through Tailscale to Jenkins.

**Plan for power-on before shutting down remotely.** The shutdown command powers
off the physical Ubuntu box, which also disconnects Tailscale. This setup does
not provide remote power-on. Have someone at home turn it on, arrange a separate
remote power-on method, or leave Ubuntu on. To stop only Rocky and Jenkins while
keeping Ubuntu reachable, use `nahuatl-ci stop` as shown below; use `start` to
bring them back remotely.

## After turning Ubuntu on

Power on the Ubuntu server box normally. Allow a few minutes for Rocky,
Docker, Jenkins, its agent, and the server-side SSH tunnel to start automatically.
Then run:

```bash
ssh -N -L 18081:127.0.0.1:18080 isra-server
```

Keep that terminal open. No output is normal. Open **http://127.0.0.1:18081**
and sign in with your Jenkins credentials.

Repeat this command after each server startup or whenever the local SSH tunnel
closes. If it reports `Address already in use`, check whether your previous tunnel
is still running before opening another one.

### Start the K3s staging VM

Once Ubuntu is reachable over SSH, start the separate Vagrant guest and wait for
its node to become Ready. Run this before starting a Jenkins job that deploys to
staging.

```bash
ssh isra-server 'cd ~/Projects/nahuatl-corpus-ci-infrastructure/k8s &&
  vagrant up --provider=libvirt &&
  vagrant ssh -c "sudo /usr/local/bin/k3s kubectl wait --for=condition=Ready node/nahuatl-k8s --timeout=5m"'
```

K3s is enabled inside the guest and starts when the guest boots.

## To turn Ubuntu off

Finish any GitHub Actions jobs and other staging work first. In another local
terminal, drain Jenkins and halt its VM while staging is still available:

```bash
ssh isra-server '~/.local/bin/nahuatl-ci stop'
```

After that succeeds, halt the K3s guest and check that Vagrant reports
`shutoff`:

```bash
ssh isra-server 'cd ~/Projects/nahuatl-corpus-ci-infrastructure/k8s &&
  vagrant halt && vagrant status'
```

Once both guests are shut off, run:

```bash
ssh -t isra-server '~/.local/bin/nahuatl-ci shutdown'
```

The `stop` command puts Jenkins into quiet mode, waits up to one hour for
active executors, and verifies that the CI guest is shut off. The `shutdown`
command checks the CI guest again and requests your Ubuntu sudo password to
power off the server.

The SSH connections and browser tunnel close when Ubuntu powers off.
Authentication errors or a build-drain timeout abort shutdown. If shutdown fails,
inspect the error before powering off manually. Jenkins stays quiet after a drain
failure; the recovery `start` command below resumes it.

## Status and recovery

Inspect the VM and containers:

```bash
ssh isra-server '~/.local/bin/nahuatl-ci status'
```

Inspect the staging guest:

```bash
ssh isra-server 'cd ~/Projects/nahuatl-corpus-ci-infrastructure/k8s && vagrant status'
```

Start Rocky and Jenkins manually, or resume Jenkins after an interrupted shutdown:

```bash
ssh isra-server '~/.local/bin/nahuatl-ci start'
```

Inspect startup and tunnel logs:

```bash
ssh isra-server 'journalctl --user -u nahuatl-ci.service -u nahuatl-ci-tunnel.service -b --no-pager'
```

Restart the server-side tunnel if needed:

```bash
ssh isra-server 'systemctl --user restart nahuatl-ci-tunnel.service'
```

To drain Jenkins and halt only Rocky while leaving Ubuntu on:

```bash
ssh isra-server '~/.local/bin/nahuatl-ci stop'
```

## How the automation works

The source files are in `automation/jenkins/` in the nahuatl-corpus checkout.
On Ubuntu:

- `~/.local/bin/nahuatl-ci` provides `start`, `stop`, `shutdown`, `status`, and `tunnel`.
- `nahuatl-ci.service` starts Rocky and the existing Jenkins services at boot.
- `nahuatl-ci-tunnel.service` maintains Ubuntu localhost:18080 → Rocky localhost:8080.
- User lingering is enabled so both user services start without an SSH login.
- The staging guest is managed separately with Vagrant from
  `/home/isra/Projects/nahuatl-corpus-ci-infrastructure/k8s`.

Startup checks Jenkins HTTP readiness and waits for the configured agent to
connect. It clears Jenkins quiet mode using the controller's existing admin
credentials internally. No images are built or pulled; Vagrant may perform its
normal synced-folder rsync. The existing GitHub runner resumes through its Docker
restart policy.

Ubuntu hardware power-on remains manual. No daily schedule is configured.
Startup, the agent connection, and the server-side tunnel were verified on
2026-10-26; a complete shutdown and physical reboot were not performed.
On 2026-11-19, Vagrant reported the staging guest running, K3s was enabled,
and `nahuatl-k8s` reported Ready. The staging halt and boot sequence was not
run during that check.

For ordinary Jenkins operation, no manual Vagrant commands, second server-side
tunnel, image rebuild, setup wizard, agent registration, or `.env` changes are
needed. Keep the VM and persistent volumes: do not run `vagrant destroy` or
`docker compose down -v` as part of this routine.

To disable boot automation, run on Ubuntu:

```bash
systemctl --user disable nahuatl-ci.service
systemctl --user disable --now nahuatl-ci-tunnel.service
```
