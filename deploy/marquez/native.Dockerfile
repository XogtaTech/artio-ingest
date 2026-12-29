# Marquez for a machine that is not x86-64. Its project publishes x86-64 images
# only, but what is in them is a jar and a Node program, neither with native
# code. So they are taken out of the published images as they are and put on
# a Java and a Node of this machine's own kind. Nothing in the x86-64 images is
# run, so no emulation is needed. marquez.sh builds both targets when it has to.
ARG VERSION
# hadolint ignore=DL3029
FROM --platform=linux/amd64 marquezproject/marquez:${VERSION} AS api-published
# hadolint ignore=DL3029
FROM --platform=linux/amd64 marquezproject/marquez-web:${VERSION} AS web-published

FROM eclipse-temurin:17-jre AS api
WORKDIR /usr/src/app
COPY --from=api-published /usr/src/app ./
EXPOSE 5000 5001
HEALTHCHECK --start-period=60s CMD ["curl", "-fs", "http://localhost:5001/healthcheck"]
USER 65534:65534
ENTRYPOINT ["/usr/src/app/entrypoint.sh"]

FROM node:18.20.7-alpine AS web
WORKDIR /usr/src/app
COPY --from=web-published /usr/src/app ./
ENV REACT_APP_ADVANCED_SEARCH=""
EXPOSE 3000
HEALTHCHECK --start-period=30s CMD ["wget", "-q", "-O", "/dev/null", "http://localhost:3000/"]
USER 1000:1000
ENTRYPOINT ["/usr/src/app/entrypoint.sh"]
