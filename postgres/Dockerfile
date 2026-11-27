FROM postgis/postgis:16-3.7

# pgvector is not bundled in postgis/postgis. Install the matching PGDG package
# from the live apt.postgresql.org repo already configured on this image.
RUN apt-get update \
    && apt-get install -y --no-install-recommends postgresql-16-pgvector \
    && rm -rf /var/lib/apt/lists/*
