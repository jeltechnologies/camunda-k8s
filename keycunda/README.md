# keycunda

## Running locally

Requires Java 21 and Maven 3.9+, plus a Postgres instance (or point `SPRING_DATASOURCE_URL` at
one).

```bash
cp .env.example .env
$EDITOR .env
set -a && source .env && set +a
mvn spring-boot:run
```

```bash
curl http://localhost:8080/auth/.well-known/openid-configuration
```

## Running it in the cluster

The image is built from this working tree and pushed to the MicroK8s registry (`localhost:32000`); there is no
GitHub build. From the repo root:

```bash
./build-keycunda.sh --deploy   # mvn package, docker build + push, roll the Deployment
./build-keycunda.sh --test     # same, but run the test suite first (add --deploy to also roll)
```

`./2-install-camunda-microk8s.sh` enables the registry addon (`sudo microk8s enable registry`) and runs the same
build. For `--deploy` on its own, enable the addon once by hand first.

## Verifying

```bash
mvn -q verify
```

## License

Licensed under the Apache License, Version 2.0 - see [LICENSE](LICENSE) for the full text and the
disclaimer regarding support/warranty.
