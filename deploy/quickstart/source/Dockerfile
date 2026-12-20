# The source database with its seed already inside it.
#
# The seed was a bind mount until it met a machine where Docker could not
# share the path — Desktop's file sharing, a corporate profile, a repository
# on a volume the VM cannot see. The failure is
#
#   error while creating mount source path ...: operation not permitted
#
# which is an unhelpful thing to hand somebody in the first thirty seconds of
# evaluating a product. A quickstart whose whole purpose is "nothing to set
# up" should not depend on the host's filesystem being shareable, so the seed
# is baked in and there are no bind mounts anywhere in this compose file.
FROM postgres:17
COPY seed.sql /docker-entrypoint-initdb.d/seed.sql
# The image's own postgres user (999:999), which owns PGDATA and the socket
# directory, so the entrypoint has nothing to do as root.
USER 999:999
HEALTHCHECK --interval=2s --timeout=3s --retries=30 CMD ["pg_isready", "-U", "postgres", "-d", "source"]
