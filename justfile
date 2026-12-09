####################################################################################################
#
# Using this justfile requires `just` (https://github.com/casey/just#installation)
# and Docker (https://docs.docker.com/get-started/get-docker/) with the Docker daemon running.
# Other dependencies are documented below with the recipes that need them.
#
####################################################################################################

####################################################################################################
# Settings/config
####################################################################################################

# Load a .env file if present
set dotenv-load

# The tag to use for the Postgres Docker image.
# Should match the one in `compose.yaml` and CI/CD.
pg-tag := '18.7-alpine3.24'

####################################################################################################
# Main Docker Compose stack
####################################################################################################

spur-img-tag := env('SPUR_IMG_TAG', 'latest')
dc-project := 'docker compose --profile init'

# Build/start the Compose stack with migrations and seed data if necessary (the default recipe)
dc-up:
    docker build -t ghcr.io/noahkawaguchi/spur:{{ spur-img-tag }} .
    {{ dc-project }} up -d

# Stop the project's running containers
dc-stop:
    {{ dc-project }} stop

# Remove the project's containers and volumes
[confirm('Are you sure you want to remove the containers and dev data?')]
dc-down:
    {{ dc-project }} down --volumes

####################################################################################################
# Pre-compilation step for compile time checked SQL queries without a live DB connection (needed for
# building in a Docker container)
#
# `sqlx` commands require the SQLx CLI with the feature flag for Postgres. TLS is not required to
# use the local development database in Docker. Therefore, the minimal sqlx-cli installation
# required for this project is: `cargo install sqlx-cli --no-default-features --features postgres`
####################################################################################################

# Update the `.sqlx` directory using an ephemeral Postgres container (after any query modifications)
sqlx-prep: temp-db-start && temp-db-stop
    sqlx migrate run -D {{ temp-db-url }}
    cargo sqlx prepare -D {{ temp-db-url }} -- --workspace --all-targets --all-features

####################################################################################################
# API docs (OpenAPI/Swagger UI)
####################################################################################################

# Export and preview the docs
docs: docs-export docs-preview

# Export the API docs in JSON format and save to file
docs-export:
    cargo run --bin docs > docs/openapi.json

# Run a server to preview the static docs locally (requires Python)
docs-preview:
    python3 -m http.server -d docs

####################################################################################################
# Migrations
#
# Requires the Atlas CLI (https://atlasgo.io/getting-started#installation).
####################################################################################################

# A URL to pass to Atlas so that it can create an ephemeral DB to work in
ephemeral-pg := f'docker://postgres/{{ pg-tag }}/dev'

# The master schema to be edited by hand and diffed by Atlas
schema-file := 'file://schema.sql'

# Recompute `atlas.sum` after manual changes
mg-hash:
    atlas migrate hash

# Validate all migrations
mg-validate:
    atlas migrate validate --dev-url {{ ephemeral-pg }}

# Generate a new migration file by diffing the schema
migration name:
    atlas migrate diff {{ name }} --to {{ schema-file }} --dev-url {{ ephemeral-pg }}

####################################################################################################
# Testing and code quality
#
# Additional tools to install if not using Nix:
# - For test coverage reports: https://github.com/taiki-e/cargo-llvm-cov
# - For linting (Rust): https://github.com/ast-grep/ast-grep
# - For formatting (Rust): `rustup toolchain install nightly`
# - For linting and formatting (TOML): https://github.com/tombi-toml/tombi
# - For spell checking: https://github.com/blopker/codebook
####################################################################################################

everything-flags := '--workspace --all-targets'

# Run tests, lints, format checking, and spell checking to match CI
ci-checks: (test '--quiet') lint fmt-check spell-check

# Run tests using an ephemeral Postgres container
test *ARGS: temp-db-start
    DATABASE_URL={{temp-db-url}} SQLX_OFFLINE=true \
    just test-only {{ ARGS }}; \
    status=$?; \
    just temp-db-stop; \
    exit $status

# Inner test helper with no setup/teardown (factored out for CI)
[private]
test-only *ARGS:
    cargo test {{ everything-flags }} {{ ARGS }}

# Generate test coverage report and print summary
cov *ARGS: temp-db-start && temp-db-stop
    DATABASE_URL={{temp-db-url}} SQLX_OFFLINE=true cargo llvm-cov {{ everything-flags }} {{ ARGS }}

# Generate HTML test coverage report (in `target/llvm-cov/html`) and open in browser
cov-open: (cov '--open')

# Lint with Clippy, ast-grep, and Tombi (warnings as errors)
lint:
    CARGO_BUILD_WARNINGS=deny cargo clippy {{ everything-flags }}
    ast-grep test && ast-grep scan --error
    tombi lint --error-on-warnings

# Check formatting with rustfmt and Tombi
fmt-check:
    RUSTUP_TOOLCHAIN=nightly cargo fmt --all --check && echo 'Formatting check passed'
    tombi format --error-on-warnings --check --diff

# Apply formatting changes with rustfmt and Tombi
fmt:
    RUSTUP_TOOLCHAIN=nightly cargo fmt --all
    tombi format --diff

# Check spelling with Codebook
spell-check:
    git ls-files -z | xargs -0 codebook-lsp lint

####################################################################################################
# Ephemeral Postgres container helper utilities
#
# These recipes are hidden because they are primarily meant to be used by other recipes as
# dependencies, but they can be called directly if necessary.
####################################################################################################

temp-db-name := 'spur_temp_db'
temp-db-port := env('SPUR_TEMP_DB_PORT', '55432')
temp-db-url := 'postgres://$POSTGRES_USER:$POSTGRES_PASSWORD@localhost:' \
               + temp-db-port + '/$POSTGRES_DB'

# Start an ephemeral Postgres container and wait until it's ready
[private]
temp-db-start:
    if docker inspect {{ temp-db-name }} >/dev/null 2>&1; then \
        docker rm -f {{ temp-db-name }}; sleep 3; \
    fi
    docker run --rm --name {{ temp-db-name }} --env-file .env -p {{ temp-db-port }}:5432 -d \
        postgres:{{ pg-tag }}
    until docker exec {{ temp-db-name }} pg_isready > /dev/null 2>&1; do sleep 1; done

# Stop the ephemeral Postgres container (also removing it)
[private]
temp-db-stop:
    docker stop {{ temp-db-name }}
