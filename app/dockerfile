# Build stage. CGO off so the binary runs on a plain alpine base.
FROM golang:1.23-alpine AS build
WORKDIR /src
COPY go.mod ./
COPY *.go ./
ARG VERSION=dev
ARG COMMIT=none
ARG BUILT_AT=unknown
RUN CGO_ENABLED=0 go build -trimpath \
    -ldflags "-s -w -X main.version=${VERSION} -X main.commit=${COMMIT} -X main.builtAt=${BUILT_AT}" \
    -o /out/delivery-app .

# Runtime stage. busybox wget comes with alpine, which is what the PostSync
# smoke-test hook uses; there is no shell-less distroless variant because the
# hook has to run something.
FROM alpine:3.20
RUN addgroup -S app && adduser -S -G app app
COPY --from=build /out/delivery-app /usr/local/bin/delivery-app
USER app
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/delivery-app"]
