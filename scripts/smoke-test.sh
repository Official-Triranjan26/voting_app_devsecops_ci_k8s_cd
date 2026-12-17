#!/bin/bash

set -e

check_url() {
    URL=$1

    echo "Checking $URL"

    for i in {1..20}; do
        if curl -fsS "$URL" > /dev/null; then
            echo "$URL is responding"
            return 0
        fi

        echo "Waiting for $URL..."
        sleep 3
    done

    echo "$URL failed to respond"
    return 1
}

check_url http://localhost:8080/
check_url http://localhost:8081/

echo "All smoke tests passed!"