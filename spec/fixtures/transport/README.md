`localhost.crt` and `localhost.key` are a self-signed certificate for
`localhost` and `127.0.0.1`, used only by the transport specs to run a TLS
server on the loopback interface. They protect nothing.

    openssl req -x509 -newkey rsa:2048 -nodes -keyout localhost.key -out localhost.crt \
      -days 36500 -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1"
