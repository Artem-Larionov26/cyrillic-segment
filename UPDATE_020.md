# Обновление с 0.1.0 до 0.2.0

Используй прежнюю папку cyrillic_segment. Имя папки и Compose-проекта сохраняются: так Docker подключит тот же том с твоими данными.

1. Распакуй архив в родительскую папку «Курсач 5 сем» с заменой файлов внутри существующей cyrillic_segment. Не создавай вложенную cyrillic_segment/cyrillic_segment и не удаляй том базы.
2. Открой PowerShell и перейди в проект:

```powershell
cd "C:\Users\User\Desktop\Курсач 5 сем\cyrillic_segment"
```

3. Сохрани резервную копию через файл внутри контейнера, без преобразования кодировки PowerShell:

```powershell
docker compose exec -T db pg_dump -U postgres -d manuscripts -f /tmp/manuscripts_before_020.sql
docker compose cp db:/tmp/manuscripts_before_020.sql ./manuscripts_before_020.sql
```

При ошибке любой команды остановись. Копия должна появиться в папке проекта.

4. Пересобери контейнер. Имеющийся том базы используется повторно:

```powershell
docker compose up --build -d --wait
```

5. Обнови расширение в базе:

```powershell
docker compose exec -T db psql -U postgres -d manuscripts -v ON_ERROR_STOP=1 -c "ALTER EXTENSION cyrillic_segment UPDATE TO '0.2.0';"
```

Скрипт миграции только добавляет функции и таблицы оценки. Он не удаляет и не пересоздаёт прежние dictionary и corrections. ALTER EXTENSION выполняет обновление транзакционно.

6. Проверь версию и старый словарь:

```powershell
docker compose exec -T db psql -U postgres -d manuscripts -P pager=off -c "SELECT extname, extversion FROM pg_extension WHERE extname='cyrillic_segment';"
docker compose exec -T db psql -U postgres -d manuscripts -P pager=off -c "SELECT * FROM cyrillic_segment.segment_tokens('храмъонувидел','demo');"
```

Ожидается 0.2.0 и три известных слова.

7. Проверь функции:

```powershell
docker compose cp tests/quality.sql db:/tmp/quality.sql
docker compose exec -T db psql -U postgres -d manuscripts -v ON_ERROR_STOP=1 -P pager=off -f /tmp/quality.sql
```

Ожидаются NOTICE «Проверки оценки качества пройдены» и ROLLBACK. Откат специально удаляет тестовые изменения; идентификаторы запусков могут иметь пропуски, так как значения последовательностей не откатываются.

8. Затем выполни учебную демонстрацию из QUALITY.md.

Не выполняй DROP EXTENSION, docker compose down -v или прежний demo.sql для обновления. Первые две команды удаляют данные, а demo.sql сбрасывает учебный профиль demo.
