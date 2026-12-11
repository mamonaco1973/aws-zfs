# Self-Hosted ZFS + Active Directory on AWS: NFS and SMB File Sharing

Shared file storage for Linux and Windows, served by a **self-hosted ZFS file
server** instead of a managed service, and secured with a **mini-AD** domain.
One Ubuntu host builds a raidz1 ZFS pool from three EBS volumes, joins the
domain, and serves the same datasets over **NFSv4** to Linux and over **SMB**
to Windows. Hourly ZFS snapshots show up in Windows Explorer as
**Previous Versions**. Every login uses an AD account.

| Piece | Where | Role |
|---|---|---|
| **ZFS file server** | private subnet | Ubuntu 26.04; pool `tank` (raidz1, 3 × gp3); joined to AD; exports `/home` and `/data` over NFSv4 and shares them through Samba; SSM only |
| **NFS client** | public subnet | Ubuntu 26.04; joined to AD with SSSD; mounts `/home` and `/data` from the ZFS server; SSH from the internet |
| **Windows Server 2022** | public subnet | joined to AD; RSAT for managing users; maps `data` as `Z:` and the user's home as `H:` |
| **mini-AD** (Samba DC) | private subnet | users, groups, POSIX IDs, DNS, Kerberos |
| **Secrets Manager** | regional | AD admin and user passwords |
| **NAT gateway** | public subnet | outbound internet for the private subnet |

## Architecture

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="architecture-dark.svg">
  <img alt="An SSH client reaches the NFS client, an Ubuntu 26.04 host in the public subnet, and an RDP client reaches a Windows Server 2022 admin host. Both use the ZFS file server, an Ubuntu 26.04 host in the private subnet with a raidz1 pool of three gp3 EBS volumes: the Linux client mounts /home and /data over NFSv4, and Windows maps the same data as drive Z: and the user's home as H: over SMB. All three hosts read the AD join password from Secrets Manager and join the mini-AD domain controller, which shares the private subnet and reaches the internet through a NAT gateway." src="architecture-light.svg">
</picture>

Regenerate with `python3 make_diagram.py`.

- **`01-directory/`**: the VPC (`zfs-vpc`, 10.0.0.0/24), a public VM subnet,
  a private subnet, the NAT gateway, the AD passwords in Secrets Manager,
  and the
  [`module-aws-mini-ad`](https://github.com/mamonaco1973/module-aws-mini-ad)
  Samba DC with users and POSIX attributes from `users.json`.
- **`02-servers/`**: the ZFS server and its three data volumes
  (`zfs.tf`), the NFS client (`linux.tf`), the Windows host (`windows.tf`),
  their IAM role and security groups.

## Why self-hosted ZFS

The managed options each cover part of the picture: EFS speaks NFS only,
and FSx for Windows speaks SMB only. One ZFS host gives both protocols on
the same files, plus features a managed NFS share doesn't expose:

- **Snapshots**: instant, space-efficient, browsable from Linux under
  `.zfs/snapshot` and from Windows as Previous Versions.
- **Compression**: `zstd` on every dataset; `zfs get compressratio` shows
  the saving.
- **Quotas**: per user (`userquota@jsmith`) and per group
  (`groupquota@mcloud-users`), by AD name.
- **Redundancy you can see**: `zpool status` shows the raidz1 vdev and each
  disk.

The trade-off is that you run it: one instance in one AZ, patched and
backed up by you. FSx for OpenZFS is the managed way to run ZFS, but it
serves NFS only.

## How the server works

1. At boot the server installs OpenZFS, the NFS server, Samba and the AD
   join tools, then waits for the three EBS volumes. It finds each one by
   volume ID under `/dev/disk/by-id`, so NVMe device order doesn't matter.
2. It creates pool `tank` as raidz1 over the three disks, with
   `compression=zstd`, `xattr=sa`, `acltype=posixacl` and `atime=off`, and two
   datasets: `tank/home` mounted at `/home` and `tank/data` at `/data`.
3. It reads the AD admin password from Secrets Manager and joins the domain
   with `realm join`. SSSD is set for short names (`jsmith`, not
   `jsmith@mcloud.mikecloud.com`) and the POSIX IDs stored in AD, so the
   server and the client agree on every UID and GID.
4. Samba runs in ADS mode with SSSD as its ID map backend and shares each
   user's home as `homes` and `/data` as `data`. New files are group
   `mcloud-users`, mode `0770`. `shadow_copy2` maps the ZFS snapshots to
   Previous Versions.
5. It creates the four lab users' home directories (`0700`), sets a 5 GB
   quota on each, and makes `/data` group `mcloud-users`, mode `2770`, with a
   20 GB group quota. It clones this repository into `/data/aws-zfs`.
6. A systemd timer takes a recursive snapshot of `tank` every hour, named
   `auto-YYYY.MM.DD-HH.MM` (UTC), and keeps the latest 24.
7. Last, it writes `/etc/exports`:

   ```
   /home 10.0.0.0/24(rw,sync,no_subtree_check,no_root_squash,sec=sys,fsid=1)
   /data 10.0.0.0/24(rw,sync,no_subtree_check,root_squash,sec=sys,fsid=2)
   ```

   `/home` uses `no_root_squash` so `pam_mkhomedir` on a client can create a
   new user's home directory at first login. `/data` keeps `root_squash`:
   root on a client is `nobody` there.

The NFS client joins the domain the same way, then retries mounting `/home`
until the server's exports exist, so a successful mount means the server is
fully built. The Windows host joins the domain, allows `mcloud-users` to sign
in over RDP, and maps `\\<zfs-server>\data` as `Z:` and
`\\<zfs-server>\%USERNAME%` as `H:` at every login.

Members of **`linux-admins`** get passwordless sudo on both Linux hosts.

| User | Groups | sudo on Linux |
|---|---|---|
| jsmith | mcloud-users, us, linux-admins, Domain Admins | yes |
| edavis | mcloud-users, us | no |
| rpatel | mcloud-users, india, linux-admins, Domain Admins | yes |
| akumar | mcloud-users, india | no |

| Group | gidNumber |
|---|---|
| mcloud-users | 10001 |
| us | 10002 |
| india | 10003 |
| linux-admins | 10004 |

## NFS security: `sec=sys`

The exports use AUTH_SYS: the server trusts the UID the client sends, and
access is limited to the VPC CIDR by the export and by the security group.
It works here because SSSD gives both hosts the same UIDs from AD. Root on
any host in the VPC can act as any user over NFS, which is the same trust
model as EFS without IAM authorization. Kerberized NFS (`sec=krb5p`) would
close that gap at the cost of service principals, keytabs and `rpc.gssd`
on every host.

## Security groups

```
internet ─22────▶ NFS client ─2049─▶ ZFS server
internet ─3389──▶ Windows ───445──▶ ZFS server
```

The NFS client and Windows are open to `0.0.0.0/0` on their ports; every
login still needs an AD account. The ZFS server (`zfs-sg`) accepts 2049, 445
and ICMP from the VPC CIDR only and has no public address, like the DC.
Admin access to all three hosts is through **SSM Session Manager**.

## Prerequisites

* [An AWS Account](https://aws.amazon.com/console/)
* [Install AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html)
* [Install Terraform](https://developer.hashicorp.com/terraform/install)
* [Install jq](https://jqlang.github.io/jq/download/)

If this is your first time watching our content, we recommend starting with
this video: [AWS + Terraform: Easy Setup](https://youtu.be/BCMQo0CB9wk).

## Deploy

```bash
git clone https://github.com/mamonaco1973/aws-zfs.git
cd aws-zfs
./apply.sh       # 1: VPC + mini-AD + secrets  2: ZFS server, NFS client, Windows
```

Everything deploys to `us-east-1`. Terraform returns before the hosts finish
booting, so `apply.sh` ends by running `validate.sh`, which waits for the
ZFS server and the NFS client to finish their user data, then checks them
over SSM Run Command. The Windows host keeps going after that: it joins the
domain and reboots.

```
NOTE: zfs-server checks
  PASS  pool tank health                 ONLINE
  PASS  pool layout                      raidz1-0 x 3 disks
  PASS  tank/home + tank/data mounted    yes yes
  PASS  NFS exports                      /data /home
  PASS  SMB shares                       [homes] [data]
  PASS  auto snapshots                   3 snapshot(s)
  PASS  jsmith quota on tank/home        5G

NOTE: nfs-client checks
  PASS  /home over NFSv4                 nfs4 ip-10-0-0-25.ec2.internal:/home
  PASS  /data over NFSv4                 nfs4 ip-10-0-0-25.ec2.internal:/data
  PASS  NFS write -> SMB read            nfs-to-smb-1765400000
  PASS  SMB write -> NFS read            smb-to-nfs
  PASS  SMB file owner seen over NFS     jsmith
```

followed by the endpoints:

```
=================================================================
ZFS + Active Directory - Validation
=================================================================
NOTE: Windows RDP Host FQDN: ec2-203-0-113-10.compute-1.amazonaws.com
NOTE: Linux SSH Host FQDN:   ec2-203-0-113-20.compute-1.amazonaws.com
NOTE: ZFS Server (private):  ip-10-0-0-25.ec2.internal
NOTE: SMB data share:        \\ip-10-0-0-25.ec2.internal\data
NOTE: Checks passed:         12/12
=================================================================
```

The NFS → SMB checks sign in to SMB as `jsmith`. The NFS client reads his
password from Secrets Manager itself, so it never appears in SSM command
history.

## Try it

1. Get a user's password from Secrets Manager:

   ```bash
   aws secretsmanager get-secret-value --secret-id rpatel_ad_credentials_zfs \
     --query SecretString --output text | jq -r .password
   ```

   Each user has a `<user>_ad_credentials_zfs` secret; the domain admin is
   `admin_ad_credentials_zfs`.

2. SSH to the **Linux SSH Host** as `rpatel`. Try `df -hT /home /data`,
   `ls -l /data` and `id`. Both mounts are `nfs4` from the ZFS server.

   ![Linux](linux.png)

3. RDP to the **Windows RDP Host** as `MCLOUD\rpatel`. `Z:` is `/data`, with
   the cloned repository; `H:` is `/home/rpatel`.

   ![Windows](windows.png)

4. Create a file in `Z:\` on Windows, then `ls -l /data` on Linux: it's
   owned by `rpatel`, group `mcloud-users`.

5. Look at the pool from the ZFS server
   (`aws ssm start-session --target <zfs-server instance id>`):

   ```bash
   sudo zpool status tank
   sudo zfs list -o name,used,avail,compressratio,mountpoint
   sudo zfs list -t snapshot
   sudo zfs userspace tank/home
   ```

6. Edit a file in `Z:\` after the next hourly snapshot, then right-click it
   and open **Properties → Previous Versions**: each snapshot that holds an
   older copy is listed and can be opened or restored. On Linux, the same
   copies are under `/data/.zfs/snapshot/` on the server. To take a snapshot
   now, run `sudo /usr/local/sbin/zfs-auto-snapshot.sh` on the server.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `validate.sh` reports user data `failed` | Read `/root/userdata.log` on that host through SSM: `aws ssm start-session --target <instance-id>`, then `sudo tail -50 /root/userdata.log`. |
| SSH rejects every AD password | The NFS client hasn't finished its domain join, or is still waiting for the ZFS server; its log shows `waiting for ...:/home` while it retries. |
| `/home` or `/data` isn't mounted on the client | On the server: `sudo exportfs -v` and `systemctl status nfs-server`. Exports are written last, so an empty list means the server's user data stopped earlier. |
| `Permission denied` as root in `/data` on the client | Expected: `/data` is exported with `root_squash`. Work there as an AD user, or as root on the ZFS server. |
| `Z:` or `H:` is missing on Windows | The Windows host joins the domain and reboots after deploy; give it time. The mapping runs from `map_drives.bat` in the all-users Startup folder at each login. The boot log is `C:\ProgramData\userdata.log`. |
| No Previous Versions on Windows | A version appears only once a snapshot holds an older copy of the file. Check `zfs list -t snapshot` and `systemctl list-timers zfs-auto-snapshot.timer` on the server. |
| `id <user>` finds nothing | The user needs `uidNumber`, `gidNumber` and `uid` set in AD. SSSD caches lookups; `sudo sss_cache -E` clears it. |

## Teardown

```bash
./destroy.sh     # destroys phase 2, deletes the secrets, destroys phase 1
```

The secrets are deleted with no recovery window. The three ZFS data volumes
are destroyed with phase 2, along with everything stored on them.

## Notes

- **Lab only.** SSH, RDP and SMB on the clients are open to the internet,
  jsmith and rpatel are Domain Admins, `/home` is exported with
  `no_root_squash`, and the join uses the domain admin account. Restrict the
  security groups and use a dedicated join account for anything more.
- **Single server.** raidz1 survives the loss of one EBS volume, not the loss
  of the instance or its AZ. Back up with `zfs send` to another host or to S3
  for anything you want to keep.
- Users, groups and POSIX IDs are defined in
  `01-directory/scripts/users.json.template`.
