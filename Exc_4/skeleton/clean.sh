#!/bin/bash

echo "Cleaning the containers"
docker stop orderservice-app || true
docker rm orderservice-app || true

echo "Everything is cleaned up"