# The server on Linux with made-up chats, for directories that start a server to read its tools (Glama).
# The WhatsApp link, the Keychain and the menu bar app are macOS only: real chats need the Mac app (see the README).
FROM swift:6.2-noble AS build
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-dev && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Package.swift Package.resolved ./
RUN swift package resolve
COPY Sources Sources
COPY Tests Tests
RUN swift build -c release --product whatsapp-mcp --static-swift-stdlib \
    && cp "$(swift build -c release --show-bin-path)/whatsapp-mcp" /usr/local/bin/
RUN WHATSAPP_MCP_SUPPORT_DIR=/demo/support whatsapp-mcp demo

FROM ubuntu:24.04
# FoundationNetworking (linked by the MCP SDK) loads libcurl; WhatsAppStore reads SQLite.
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-0 libcurl4 libxml2 ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /usr/local/bin/whatsapp-mcp /usr/local/bin/whatsapp-mcp
COPY --from=build /demo /demo
ENV WHATSAPP_MCP_SUPPORT_DIR=/demo/support
ENTRYPOINT ["whatsapp-mcp"]
