  # todo
# Compile the application
  FROM golang:1.27 AS builder
WORKDIR /app
COPY . .

RUN chmod +x ./scripts/build-application.sh && ./scripts/build-application.sh


# Image to run the application
FROM alpine:latest AS run
WORKDIR /app
COPY --from=builder /app/ordersystem /app/ordersystem

CMD ["/app/ordersystem"]