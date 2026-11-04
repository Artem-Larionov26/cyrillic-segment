FROM postgres:16-bookworm
COPY cyrillic_segment.control /usr/share/postgresql/16/extension/
COPY sql/cyrillic_segment--*.sql /usr/share/postgresql/16/extension/
