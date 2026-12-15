# Image de la chaîne d'événements : une seule image, deux conteneurs (on-upload et notifier).
# Le programme lancé est choisi par « command » dans docker-compose.yml.
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY on_upload.py notifier.py ./

RUN useradd --system --uid 10001 evenements
USER evenements
