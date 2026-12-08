FROM rust:1-alpine AS build
RUN apk add --no-cache musl-dev
WORKDIR /src
COPY Cargo.toml Cargo.lock ./
COPY src src
RUN cargo build --release

FROM alpine:3
COPY --from=build /src/target/release/glint-server /usr/local/bin/glint-server
ENV DATA_DIR=/data PORT=8080
VOLUME /data
EXPOSE 8080
CMD ["glint-server"]
