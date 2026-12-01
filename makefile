.PHONY: api web dev build run-bin docs

# Run the Go API
api: 
	cd api && go run ./cmd/api

# Build the Go API
build:
	cd api && go build -o bin/api ./cmd/api

# Execute the Go API binary
run-bin:
	./api/bin/api

# Build and exceute binary with one command
build-run: build run-bin

# # Run the React + Vite frontend
# web:
# 	cd app && pnpm dev

# # Run both apps concurrently
# dev:
# 	$(MAKE) -j2 api web

# Run the API and open its docs in the browser. Ctrl+C stops everything.
DOCS_URL := http://localhost:8080/docs
OPEN := $(shell command -v open || command -v xdg-open)

docs:
	@echo "Starting the API (the first run downloads Postgres, so it can take a minute)..."
	@cd api && go run ./cmd/api & api_pid=$$!; \
	until curl -sf -o /dev/null http://localhost:8080/openapi.json; do \
		if ! kill -0 $$api_pid 2>/dev/null; then echo "The API failed to start. See the errors above."; exit 1; fi; \
		sleep 1; \
	done; \
	echo ""; \
	echo "API docs: $(DOCS_URL)"; \
	echo "Press Ctrl+C to stop the API."; \
	$(OPEN) $(DOCS_URL); \
	wait $$api_pid
