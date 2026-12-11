# ================================================================================
# FILE: zfs.tf
#
# Purpose:
#   - Provisions a self-hosted ZFS file server that replaces Amazon EFS.
#   - The server joins the mini-AD domain and serves the same datasets over
#     NFS (Linux clients) and SMB (Windows clients).
#
# Scope:
#   - ZFS security group (NFS + SMB from inside the VPC only)
#   - Three gp3 EBS data volumes for the raidz1 pool "tank"
#   - The zfs-server EC2 instance (Ubuntu 26.04, private subnet, SSM only)
#   - Volume attachments
#
# Notes:
#   - Volume IDs are passed into user data so the bootstrap can find each
#     disk by its stable /dev/disk/by-id name instead of guessing NVMe order.
#   - Attachments use skip_destroy so terraform destroy never tries to detach
#     a disk that ZFS still has open; terminating the instance releases them.
# ================================================================================

# ================================================================================
# RESOURCE: aws_security_group.zfs_sg
# ================================================================================
# Purpose:
#   - Allows NFSv4 (TCP/2049), SMB (TCP/445) and ICMP from inside the VPC.
#
# Notes:
#   - No SSH ingress: the server is administered through SSM Session Manager.
# ================================================================================
resource "aws_security_group" "zfs_sg" {
  name        = "zfs-sg"
  description = "Allow NFS and SMB to the ZFS file server from the VPC"
  vpc_id      = data.aws_vpc.ad_vpc.id

  # ------------------------------------------------------------------------------
  # INGRESS: NFSv4 (TCP/2049)
  # ------------------------------------------------------------------------------
  ingress {
    description = "NFSv4 from the VPC"
    from_port   = 2049
    to_port     = 2049
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.ad_vpc.cidr_block]
  }

  # ------------------------------------------------------------------------------
  # INGRESS: SMB (TCP/445)
  # ------------------------------------------------------------------------------
  ingress {
    description = "SMB from the VPC"
    from_port   = 445
    to_port     = 445
    protocol    = "tcp"
    cidr_blocks = [data.aws_vpc.ad_vpc.cidr_block]
  }

  # ------------------------------------------------------------------------------
  # INGRESS: ICMP (Ping)
  # ------------------------------------------------------------------------------
  ingress {
    description = "ICMP from the VPC"
    from_port   = -1
    to_port     = -1
    protocol    = "icmp"
    cidr_blocks = [data.aws_vpc.ad_vpc.cidr_block]
  }

  # ------------------------------------------------------------------------------
  # EGRESS: ALL
  # ------------------------------------------------------------------------------
  egress {
    description = "Allow all outbound traffic"
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "zfs-sg"
  }
}

# ================================================================================
# RESOURCE: aws_ebs_volume.zfs_disk
# ================================================================================
# Purpose:
#   - Three encrypted gp3 volumes that become the raidz1 vdev of pool "tank".
#
# Notes:
#   - raidz1 over three disks survives the loss of any one disk; usable
#     space is roughly two disks' worth.
#   - Volumes must live in the same AZ as the instance (the ad-subnet AZ).
# ================================================================================
resource "aws_ebs_volume" "zfs_disk" {
  count             = 3
  availability_zone = data.aws_subnet.ad_subnet.availability_zone
  size              = var.zfs_disk_size_gb
  type              = "gp3"
  encrypted         = true

  tags = {
    Name = "mcloud-zfs-disk-${count.index + 1}"
  }
}

# ================================================================================
# RESOURCE: aws_instance.zfs_server
# ================================================================================
# Purpose:
#   - Ubuntu 26.04 host that builds the ZFS pool, joins the domain and serves
#     /home and /data over NFS and SMB.
#
# Notes:
#   - Lives in the private ad-subnet with no public IP; outbound access is
#     through the NAT gateway and admin access is through SSM.
# ================================================================================
resource "aws_instance" "zfs_server" {

  ami           = data.aws_ami.ubuntu_ami.id
  instance_type = "t3.medium"

  # ------------------------------------------------------------------------------
  # Networking
  # ------------------------------------------------------------------------------
  subnet_id                   = data.aws_subnet.ad_subnet.id
  vpc_security_group_ids      = [aws_security_group.zfs_sg.id]
  associate_public_ip_address = false

  iam_instance_profile = aws_iam_instance_profile.ec2_secrets_profile.name

  root_block_device {
    volume_type = "gp3"
    volume_size = 16
    encrypted   = true
  }

  # ------------------------------------------------------------------------------
  # User Data Bootstrap
  # ------------------------------------------------------------------------------
  # Builds the pool, joins AD, configures NFS exports, Samba shares and the
  # hourly snapshot timer.
  user_data = templatefile("./scripts/zfs-server.sh", {
    admin_secret = "admin_ad_credentials_zfs"
    domain_fqdn  = var.dns_zone
    netbios      = var.netbios
    realm        = var.realm
    force_group  = "mcloud-users"
    vpc_cidr     = data.aws_vpc.ad_vpc.cidr_block
    volume_ids   = join(" ", aws_ebs_volume.zfs_disk[*].id)
  })

  tags = {
    Name = "zfs-server"
  }
}

# ================================================================================
# RESOURCE: aws_volume_attachment.zfs_disk
# ================================================================================
# Purpose:
#   - Attaches the three data volumes to the ZFS server.
#
# Notes:
#   - User data waits for all three disks to appear before creating the pool.
#   - skip_destroy: on destroy, the attachment is dropped from state and the
#     instance termination releases the disks, so ZFS is never yanked mid-I/O.
# ================================================================================
resource "aws_volume_attachment" "zfs_disk" {
  count        = 3
  device_name  = ["/dev/sdf", "/dev/sdg", "/dev/sdh"][count.index]
  volume_id    = aws_ebs_volume.zfs_disk[count.index].id
  instance_id  = aws_instance.zfs_server.id
  skip_destroy = true
}
