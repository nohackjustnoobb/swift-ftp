FROM alpine:3.22

RUN apk add --no-cache openssh openssl py3-openssl py3-pyftpdlib vsftpd \
    && adduser -D -H -h / ftpuser \
    && echo 'ftpuser:test-password' | chpasswd \
    && mkdir -p "/srv/ftp/files/archive dir" /var/empty \
    && chown -R ftpuser:ftpuser /srv/ftp/files

COPY server.sh ftp_server.py /
ENTRYPOINT ["sh", "/server.sh"]
