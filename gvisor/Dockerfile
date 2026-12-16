FROM alpine:3.25.0
COPY install-gvisor.sh /
COPY add-runsc-runtime.sh /
COPY --chmod=755 run.sh /
CMD ["./run.sh"]
