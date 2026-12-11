# ================================================================================
# FILE: linux.tf
#
# Purpose:
#   - Provisions an Ubuntu 26.04 NFS client for the ZFS file server.
#   - Joins the instance to the Active Directory domain.
#
# Scope:
#   - Linux EC2 instance provisioning.
#   - NFSv4 mounts of /home and /data from zfs-server.
#   - AD integration (realm join + SSSD) for SSH logins.
#
# Notes:
#   - The Ubuntu 26.04 AMI is resolved in main.tf.
#   - User data waits for the ZFS server's exports before mounting.
# ================================================================================

# ================================================================================
# RESOURCE: aws_instance.nfs_client
# ================================================================================
# Purpose:
#   - Public SSH host for AD users; home directories live on ZFS over NFS.
# ================================================================================
resource "aws_instance" "nfs_client" {

  ami           = data.aws_ami.ubuntu_ami.id
  instance_type = "t3.medium"

  # ------------------------------------------------------------------------------
  # Networking
  # ------------------------------------------------------------------------------
  subnet_id = data.aws_subnet.vm_subnet_1.id

  vpc_security_group_ids = [
    aws_security_group.ad_ssh_sg.id
  ]

  associate_public_ip_address = true

  # ------------------------------------------------------------------------------
  # IAM Instance Profile
  # ------------------------------------------------------------------------------
  # Grants access to required AWS services such as SSM and Secrets Manager.
  iam_instance_profile = aws_iam_instance_profile.ec2_secrets_profile.name

  # ------------------------------------------------------------------------------
  # User Data Bootstrap
  # ------------------------------------------------------------------------------
  # Joins AD, waits for the ZFS server, then mounts /home and /data over NFSv4.
  user_data = templatefile("./scripts/nfs-client.sh", {
    admin_secret = "admin_ad_credentials_zfs"
    domain_fqdn  = var.dns_zone
    zfs_server   = aws_instance.zfs_server.private_dns
  })

  tags = {
    Name = "nfs-client"
  }
}
