FROM alpine:3.20
# git-daemon is a separate package on Alpine: installing only 'git' leaves
# 'git daemon' unavailable, which is exactly the subcommand this image exists for.
RUN apk add --no-cache git git-daemon
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
EXPOSE 9418
ENTRYPOINT ["/entrypoint.sh"]
