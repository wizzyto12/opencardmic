FROM python:3.12-slim
RUN useradd --uid 10001 --create-home ocm && mkdir /data && chown ocm /data
COPY server.py catalog.py firmware.py live.py phonelogs.py sidestore.py /app/
USER ocm
ENV OCM_DIR=/data
VOLUME /data
EXPOSE 8791
HEALTHCHECK --interval=30s --timeout=3s CMD python3 -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8791/v1/ping', timeout=2).status==200 else 1)"
CMD ["python3", "/app/server.py", "--dir", "/data"]
