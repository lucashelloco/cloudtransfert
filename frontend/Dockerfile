# Image du frontend : nginx sans privilèges root, pages statiques.
FROM nginxinc/nginx-unprivileged:1.27-alpine

COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY index.html t.html envoi.js telechargement.js style.css /usr/share/nginx/html/

EXPOSE 8080
