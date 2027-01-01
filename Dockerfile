FROM elixir:1.19.5-otp-28-alpine AS build

WORKDIR /app

RUN apk add --no-cache build-base git

COPY mix.exs mix.lock ./
RUN mix local.hex --force && mix local.rebar --force
RUN MIX_ENV=prod mix deps.get --only prod

COPY config config
COPY lib lib
COPY priv priv
COPY assets assets

RUN MIX_ENV=prod mix assets.deploy
RUN MIX_ENV=prod mix release

FROM elixir:1.19.5-otp-28-alpine AS runtime

WORKDIR /app

RUN apk add --no-cache libstdc++ openssl ncurses-libs

RUN addgroup -S appuser && adduser -S -G appuser -h /app appuser && chown appuser:appuser /app

COPY --from=build --chown=appuser:appuser /app/_build/prod/rel/sheetfolio ./

USER appuser

ENV PHX_SERVER=true

CMD ["/app/bin/sheetfolio", "start"]
