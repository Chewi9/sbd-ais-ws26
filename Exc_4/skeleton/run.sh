#!/bin/sh

# todo
# docker build
# docker run db
# docker run orderservice

set -e

echo "1. Creating persistent volume for the db"
docker volume create pgdata || true


echo "2. Initializing the PostgreSQL container"
docker run -d --name postgres-db --network host \
-e POSTGRES_DB=order -e POSTGRES_USER=docker -e POSTGRES_PASSWORD=docker \
-v pgdata:/var/lib/postgresql/18/docker postgres:18 \
|| echo "PostgreSQL container already running"


echo "3. Downloading the PostgreSQL Extension in VSCode and creating the conection to the database"


echo "4. Compiling the multistage image of the Dockerfile"
docker build -t orderservice .


echo "5. Change the buil-application.sh file to be executable (just in case it is not executable)"


echo "6. Changing the port in debug.env file to 5432"


echo "7. Initializing the Orderservice container"
docker run -d --name orderservice-app --network host --env-file debug.env orderservice


echo "8. Checking logs to see if everything is running"
docker logs orderservice-app