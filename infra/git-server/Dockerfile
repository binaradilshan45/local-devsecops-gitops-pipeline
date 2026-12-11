FROM alpine:3.21

RUN apk add --no-cache git git-daemon apache2 apache2-utils \
    && mkdir -p /var/lib/git /run/apache2 /var/www/localhost/htdocs \
    && echo "ok" > /var/www/localhost/htdocs/healthz

COPY httpd-git.conf /etc/apache2/conf.d/git.conf
COPY entrypoint.sh /usr/local/bin/entrypoint.sh

RUN sed -i 's/\r$//' /usr/local/bin/entrypoint.sh \
    && chmod +x /usr/local/bin/entrypoint.sh

EXPOSE 80

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
