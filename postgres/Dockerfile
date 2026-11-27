FROM postgis/postgis:16-3.5

# pgvector is not bundled in postgis/postgis. The PGDG apt repo is already
# configured on this image, but bullseye-pgdg was EOLed and moved off
# apt.postgresql.org — point at the archive before installing.
# See https://apt-archive.postgresql.org/
RUN find /etc/apt -type f \( -name '*.list' -o -name '*.sources' \) -print0 \
    | xargs -0 -r sed -i 's|apt\.postgresql\.org|apt-archive.postgresql.org|g' \
    && apt-get update \
    && apt-get install -y --no-install-recommends postgresql-16-pgvector \
    && rm -rf /var/lib/apt/lists/*
