FROM python:3.13-slim-trixie@sha256:8ecf205d1da0963036b80808e1d91b2a92c6eb305ecf9e663b5b4934e33d0f1f
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=/app/eval-loop
WORKDIR /app/eval-loop/cloud
COPY eval-loop/cloud/requirements.txt .
# Drop the installer and its bundled dependencies from the runtime.
RUN pip install --no-cache-dir --only-binary=:all: --require-hashes -r requirements.txt \
 && python -m pip uninstall --yes pip \
 && python -c "import pathlib, shutil, sysconfig; shutil.rmtree(pathlib.Path(sysconfig.get_path('stdlib')) / 'ensurepip')"
COPY arena-scenarios.json /app/
COPY eval-loop/film_feedback.py eval-loop/drill_gallery.html /app/eval-loop/
COPY eval-loop/cloud/app.py eval-loop/cloud/objects.py eval-loop/cloud/login.html eval-loop/cloud/atlas.html ./
USER 65532:65532
CMD ["gunicorn","--bind=0.0.0.0:8080","--workers=1","--threads=12","--timeout=65","--worker-tmp-dir=/tmp","app:app"]
