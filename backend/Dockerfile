FROM python:3.12-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1
RUN apt-get update && apt-get install -y --no-install-recommends libseccomp2 && rm -rf /var/lib/apt/lists/*
# Word files are converted to PDF. The fonts match the widths of Calibri, Cambria, Arial and Times New Roman.
RUN apt-get update && apt-get install -y --no-install-recommends \
    libreoffice-writer-nogui libreoffice-math-nogui fonts-crosextra-carlito fonts-crosextra-caladea \
    fonts-liberation2 fonts-dejavu-core fonts-opensymbol fonts-lohit-taml fonts-lohit-deva \
    && rm -rf /var/lib/apt/lists/* && fc-cache -f
WORKDIR /app
RUN groupadd --gid 10001 achuppori \
    && useradd --uid 10001 --gid 10001 --no-create-home --shell /usr/sbin/nologin achuppori
COPY requirements.txt ./requirements.txt
RUN python -m pip install --require-hashes -r requirements.txt
COPY --chown=10001:10001 app/ ./app/
COPY --chown=10001:10001 deployment_check.py ./deployment_check.py
USER 10001:10001
CMD ["python", "-m", "uvicorn", "app.main:app", "--host", "127.0.0.1", "--port", "8010", "--workers", "1", "--proxy-headers", "--forwarded-allow-ips=127.0.0.1"]
