# Обновление с 0.2.0 до 0.3.0

Работаем в существующей папке cyrillic_segment и ветке feature/fuzzy-segmentation. Архив обновления содержит только новые и изменённые файлы. Он не содержит .git и .gitignore, поэтому не перезаписывает твою историю Git и исключения резервных копий.

1. Убедись, что Docker Desktop работает. Открой PowerShell:

```powershell
cd "C:\Users\User\Desktop\Курсач 5 сем\cyrillic_segment"
git status --short
git branch --show-current
```

Перед распаковкой ожидаем чистую рабочую папку и feature/fuzzy-segmentation. Если есть собственные изменения — сохрани их отдельным коммитом или пришли вывод для разбора.

2. Сохрани базу до обновления:

```powershell
docker compose exec -T db pg_dump -U postgres -d manuscripts -f /tmp/manuscripts_before_030.sql
docker compose cp db:/tmp/manuscripts_before_030.sql ./manuscripts_before_030.sql
```

При ошибке остановись. Не используй перенаправление вывода pg_dump через PowerShell: файл создаётся внутри контейнера и копируется без преобразования кодировки.

3. Распакуй архив в родительскую папку «Курсач 5 сем» с заменой файлов внутри существующей cyrillic_segment. Не создавай дополнительную вложенную папку. Git-ветка при распаковке сохраняется. sql/cyrillic_segment--0.2.0--0.3.0.sql и FUZZY.md должны появиться в проекте.

4. Пересобери контейнер из обновлённых файлов и примени миграцию:

```powershell
docker compose up --build -d --wait
docker compose exec -T db psql -U postgres -d manuscripts -v ON_ERROR_STOP=1 -c "ALTER EXTENSION cyrillic_segment UPDATE TO '0.3.0';"
docker compose exec -T db psql -U postgres -d manuscripts -P pager=off -c "SELECT extname, extversion FROM pg_extension WHERE extname='cyrillic_segment';"
```

Ожидаем 0.3.0. Миграция добавляет функции и индекс, два поля истории и обновляет функцию запуска оценки. Прежние словари, подтверждения и результаты не удаляются. Существующие интерфейсы exact-сегментации сохранены.

5. Запусти проверки и демонстрацию:

```powershell
docker compose cp tests/fuzzy.sql db:/tmp/fuzzy.sql
docker compose exec -T db psql -U postgres -d manuscripts -v ON_ERROR_STOP=1 -P pager=off -f /tmp/fuzzy.sql
docker compose cp sql/fuzzy_demo.sql db:/tmp/fuzzy_demo.sql
docker compose exec -T db psql -U postgres -d manuscripts -v ON_ERROR_STOP=1 -P pager=off -f /tmp/fuzzy_demo.sql
```

Первый сценарий выводит «Проверки нечёткого режима пройдены» и ROLLBACK. Второй показывает два fuzzy-совпадения, сравнение F1, превращение подтверждённых форм в exact и отрицательный пример. Подробности — FUZZY.md. Старые check.sql и quality.sql также можно запускать теми же командами, заменив имя файла.

6. После успешных проверок посмотри изменения и сохрани их:

```powershell
git diff --stat
git status --short
git add .
git diff --cached --stat
git commit -m "Add optional fuzzy segmentation and exact/fuzzy evaluation"
git push -u origin feature/fuzzy-segmentation
```

Убедись, что manuscripts_before_030.sql не находится в staged-списке. Не создавай тег 0.3.0 до успешной проверки у себя. После проверки решим вопрос объединения с main. Коммиты и ветки не откатывают миграции PostgreSQL — база сохраняется отдельно.

Не выполняй DROP EXTENSION, down -v или удаление тома для обновления.
