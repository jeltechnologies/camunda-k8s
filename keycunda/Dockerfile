# Runtime image only: the jar is built on the host by ../build-keycunda.sh (mvn package), which then
# builds and pushes this to the local MicroK8s registry. There is no GitHub/GHCR build any more.
FROM eclipse-temurin:21-jre-alpine
WORKDIR /app
COPY target/keycunda-*.jar app.jar
EXPOSE 8080
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
