# One image for TWO roles (the GRACE_ROLE env var selects app vs. operator). Build context = the code/ folder.
#   docker build -t grace:dev code/
#
# Uses a multi-stage build: the "build" stage compiles the Elixir release, then the "app" stage only copies
# the result (the final image stays small, without the build toolchain).

# --- Stage 1: build the production release ---
FROM elixir:1.16-alpine AS build
RUN apk add --no-cache build-base git
WORKDIR /src
ENV MIX_ENV=prod
# Copy the dependency manifests first, then download deps — so the Docker layer cache is not wasted when the
# code changes but the dependencies stay the same.
COPY app/mix.exs app/mix.lock* ./
RUN mix local.hex --force && mix local.rebar --force && mix deps.get --only prod
COPY app/ .
RUN mix deps.compile && mix release

# --- Stage 2: runtime image ---
# The SAME base as the builder so the crypto NIF links against a matching OpenSSL (avoiding the
# "EVP_MD_CTX_get_size_ex: symbol not found" error caused by an alpine/OpenSSL mismatch).
FROM elixir:1.16-alpine AS app
# wget (for the preStop hook) is already in busybox; add curl + kubectl for the operator role.
RUN apk add --no-cache curl \
 && ARCH=$(case "$(uname -m)" in x86_64) echo amd64;; aarch64|arm64) echo arm64;; *) echo amd64;; esac) \
 && curl -sSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/v1.30.0/bin/linux/${ARCH}/kubectl" \
 && chmod +x /usr/local/bin/kubectl
WORKDIR /app
# Copy the built release from the "build" stage.
COPY --from=build /src/_build/prod/rel/grace_convergence ./
ENV HOME=/app
# Port 4000 = HTTP (probe/drain); 4369 = epmd (BEAM node discovery for distribution).
EXPOSE 4000 4369
CMD ["bin/grace_convergence", "start"]
