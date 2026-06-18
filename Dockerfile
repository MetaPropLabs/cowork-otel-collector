FROM otel/opentelemetry-collector-contrib:0.154.0

COPY honeycomb-sidebyside-collector.yaml /etc/otelcol/config.yaml
CMD ["--config=/etc/otelcol/config.yaml"]
 
