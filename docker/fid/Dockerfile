ARG IDDM_VERSION

FROM radiantone/fid:$IDDM_VERSION

COPY ./fid-start.sh /opt/radiantone/fid-start.sh
RUN chmod +x /opt/radiantone/fid-start.sh

COPY ./hdap-migration.sh /opt/radiantone/hdap-migration.sh
RUN chmod +x /opt/radiantone/hdap-migration.sh

ENTRYPOINT [ "/opt/radiantone/fid-start.sh" ]