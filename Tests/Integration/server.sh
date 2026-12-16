#!/bin/sh
set -eu

if [ "$1" = sftp ]; then
    ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
    exec /usr/sbin/sshd -D -e -h /etc/ssh/ssh_host_ed25519_key \
        -o PasswordAuthentication=yes -o ChrootDirectory=/srv/ftp \
        -o ForceCommand=internal-sftp -o 'Subsystem=sftp internal-sftp'
fi

if [ "$1" != ftp ]; then
    openssl req -quiet -x509 -newkey rsa:2048 -noenc -days 1 \
        -subj /CN=127.0.0.1 -addext 'subjectAltName=IP:127.0.0.1' \
        -keyout /tmp/server.key -out /tmp/server.pem
fi

if [ "$1" != implicit ]; then
    exec python3 /ftp_server.py "$1"
fi

cat > /etc/vsftpd.conf <<CONFIG
listen=YES
listen_ipv6=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
local_root=/srv/ftp
chroot_local_user=YES
secure_chroot_dir=/var/empty
pasv_address=127.0.0.1
pasv_min_port=${PASSIVE_PORT}
pasv_max_port=${PASSIVE_PORT}
ssl_enable=YES
implicit_ssl=YES
force_local_logins_ssl=YES
force_local_data_ssl=YES
require_ssl_reuse=NO
rsa_cert_file=/tmp/server.pem
rsa_private_key_file=/tmp/server.key
CONFIG

exec /usr/sbin/vsftpd /etc/vsftpd.conf
