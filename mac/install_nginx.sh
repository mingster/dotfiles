#!/usr/bin/env bash


brew install nginx



# The default port has been set in /usr/local/etc/nginx/nginx.conf to 8080 so that nginx can run without sudo.

# nginx will load all files in /usr/local/etc/nginx/servers/.

# To start nginx now and restart at login:
#  brew services start nginx
# Or, if you don't want/need a background service you can just run:
#  /usr/local/opt/nginx/bin/nginx -g daemon\ off\;


# https://gist.github.com/kevmo/236098a460773c99e373cb2e1f325b99

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
nginx_etc="$(brew --prefix)/etc/nginx"

mv "$nginx_etc/nginx.conf" "$nginx_etc/nginx.conf.bak" && cp "$nginx_etc/nginx.conf.bak" "$nginx_etc/nginx.conf"

mkdir -p /var/www/html

# copy init config
cp -r "$repo/etc/nginx/." "$nginx_etc/" || exit 1

brew services start nginx


# browse http://localhost:8080
open http://localhost:8080
