-- =====================================================================
-- ПРОЄКТ 2. REVENUE METRICS (аналіз грошових надходжень)
-- Мета: підготувати дані для дашборду в Tableau Public, за яким
--       продуктові менеджери відстежують динаміку revenue і paid users.
-- Джерело: PostgreSQL, схема project
--          games_payments   (платежі: user_id, payment_date, revenue_amount_usd)
--          games_paid_users (профіль: user_id, language, age)
-- Період даних: 2022-03-01 ... 2022-12-31 (10 місяців)
-- Результат: 1 рядок = місяць x мова x вік; усі колонки АДИТИВНІ
-- =====================================================================
-- ПЕРЕВІРКА ЯКОСТІ ДАНИХ (виконана до розрахунків)
--   383 унікальні користувачі, дублів і пропусків немає
--   вік 14-44; мови: uk 266, ru 109, en 8
--   усі платники мають профіль (LEFT JOIN нічого не втрачає)
--   кожен користувач платить в одній грі, тому game_name не потрібен
--   суми платежів 12.00 - 65.79 USD, повернень і від'ємних сум немає
-- =====================================================================
-- ВИЗНАЧЕННЯ МЕТРИК (припущення проєкту)
--   Платний користувач у місяці : має хоча б один платіж у цьому місяці
--   MRR                         : сума всіх платежів за календарний місяць
--                                 (усі платежі вважаємо повторюваними)
--   New                         : місяць першої оплати користувача
--   Returned                    : платить, не платив минулого місяця,
--                                 але платив раніше (повернувся після паузи)
--   Churned (місяць M)          : платив у M-1 і не платить у M
--   Churned revenue (місяць M)  : сума за M-1 від тих, хто не заплатив у M
--   Expansion / Contraction     : зміна місячної суми користувача, який
--                                 платив і в M-1, і в M (більше / менше)
--   Баланс users   : prev_paid + new + returned - churned = paid
--   Баланс revenue : prev_mrr + new + returned + expansion
--                    - contraction - churned_revenue = mrr
--   Березень 2022: попереднього місяця немає, тому prev, churn,
--                  expansion, contraction дорівнюють 0
-- =====================================================================
-- ВІДСОТКИ І СЕРЕДНІ в SQL НЕ РАХУЄМО, їх рахує Tableau як відношення сум.
--   Так фільтри за датою, мовою і віком перераховують їх коректно.
--   ARPPU              = SUM(mrr) / SUM(paid_users)
--   Churn Rate         = SUM(churned_users) / SUM(prev_paid_users)
--   Revenue Churn Rate = SUM(churned_revenue) / SUM(prev_mrr)
--   LT (місяців)       = 1 / Churn Rate   (модельна оцінка)
--   LTV                = ARPPU x LT       (модельна оцінка)
-- =====================================================================
-- КОНТРОЛЬНА ЗВІРКА (запускати окремо: замінити останній SELECT * на цей)
--   SELECT payment_month,
--          SUM(paid_users) AS paid_users, SUM(mrr) AS mrr,
--          SUM(prev_paid_users) + SUM(new_paid_users) + SUM(returned_users)
--              - SUM(churned_users) - SUM(paid_users) AS users_check,
--          ROUND(SUM(prev_mrr) + SUM(new_mrr) + SUM(returned_mrr)
--              + SUM(expansion_mrr) - SUM(contraction_mrr)
--              - SUM(churned_revenue) - SUM(mrr), 2) AS revenue_check
--   FROM final_data GROUP BY payment_month ORDER BY payment_month;
--   Очікується: users_check = 0 і revenue_check = 0.00 в усіх місяцях;
--   сума mrr за 10 місяців = 63140.67; сума new_paid_users = 383.
-- =====================================================================
-- ЗАПИТ
-- УВАГА для DBeaver: усередині запиту немає порожніх рядків.
-- Виділити весь текст (Ctrl+A) і виконати (Ctrl+Enter).
-- =====================================================================
WITH monthly_user_revenue AS (
    -- БЛОК 1. База для всіх метрик: дохід користувача за календарний місяць
    -- Питання: скільки заплатив кожен користувач у кожному місяці?
    -- Техніка: CTE, DATE_TRUNC, агрегація SUM + GROUP BY
    -- DATE_TRUNC('month', ...) обрізає дату до 1-го числа місяця
    -- ::date прибирає час, щоб Tableau бачив чисту дату
    SELECT
        DATE_TRUNC('month', p.payment_date)::date AS payment_month,
        p.user_id,
        SUM(p.revenue_amount_usd)                 AS revenue
    FROM project.games_payments AS p
    GROUP BY 1, 2
),
user_first_month AS (
    -- БЛОК 2. Місяць першої оплати кожного користувача
    -- Питання: коли людина стала платною вперше?
    -- Техніка: агрегація MIN; за цим місяцем визначаємо "нових"
    SELECT
        user_id,
        MIN(payment_month) AS first_month
    FROM monthly_user_revenue
    GROUP BY user_id
),
paid_rows AS (
    -- БЛОК 3. Рядки за місяці, у яких користувач платив
    -- Питання: хто платив, скільки, чи був новим, повернувся,
    --          збільшив або зменшив суму порівняно з минулим місяцем?
    -- Техніка: self-join на попередній місяць (pm) + умовні CASE
    -- pm.user_id IS NULL означає, що минулого місяця платежу не було
    SELECT
        m.payment_month,
        m.user_id,
        1                                                          AS paid_users,
        m.revenue                                                  AS mrr,
        -- Новий: цей місяць є першим місяцем користувача
        CASE WHEN m.payment_month = f.first_month
             THEN 1 ELSE 0 END                                     AS new_paid_users,
        CASE WHEN m.payment_month = f.first_month
             THEN m.revenue ELSE 0 END                             AS new_mrr,
        -- Повернувся: не платив минулого місяця, але платив раніше
        CASE WHEN pm.user_id IS NULL
              AND m.payment_month > f.first_month
             THEN 1 ELSE 0 END                                     AS returned_users,
        CASE WHEN pm.user_id IS NULL
              AND m.payment_month > f.first_month
             THEN m.revenue ELSE 0 END                             AS returned_mrr,
        -- Розширення: платив минулого місяця і зараз платить БІЛЬШЕ
        CASE WHEN pm.user_id IS NOT NULL
              AND m.revenue > pm.revenue
             THEN m.revenue - pm.revenue ELSE 0 END                AS expansion_mrr,
        -- Скорочення: платив минулого місяця і зараз платить МЕНШЕ
        -- (різниця береться додатною, у формулі її віднімаємо)
        CASE WHEN pm.user_id IS NOT NULL
              AND m.revenue < pm.revenue
             THEN pm.revenue - m.revenue ELSE 0 END                AS contraction_mrr,
        -- Нулі нижче потрібні, щоб UNION ALL мав однакові колонки
        0                                                          AS prev_paid_users,
        0                                                          AS prev_mrr,
        0                                                          AS churned_users,
        0                                                          AS churned_revenue
    FROM monthly_user_revenue AS m
    JOIN user_first_month AS f
        ON m.user_id = f.user_id
    LEFT JOIN monthly_user_revenue AS pm
        ON pm.user_id = m.user_id
       AND pm.payment_month = (m.payment_month - INTERVAL '1 month')::date
),
prev_rows AS (
    -- БЛОК 4. "Тіньові" рядки: минулий місяць і відвал, записані на НАСТУПНИЙ місяць
    -- Питання: скільки людей і грошей було минулого місяця
    --          і скільки з них не заплатили цього (відвал)?
    -- Техніка: LEFT JOIN на наступний місяць; n.user_id IS NULL = платежу немає
    -- Це знаменники для Churn Rate (prev_paid_users) і Revenue Churn Rate (prev_mrr)
    SELECT
        (m.payment_month + INTERVAL '1 month')::date AS payment_month,
        m.user_id,
        0                                            AS paid_users,
        0                                            AS mrr,
        0                                            AS new_paid_users,
        0                                            AS new_mrr,
        0                                            AS returned_users,
        0                                            AS returned_mrr,
        0                                            AS expansion_mrr,
        0                                            AS contraction_mrr,
        1                                            AS prev_paid_users,
        m.revenue                                    AS prev_mrr,
        CASE WHEN n.user_id IS NULL THEN 1 ELSE 0 END          AS churned_users,
        CASE WHEN n.user_id IS NULL THEN m.revenue ELSE 0 END  AS churned_revenue
    FROM monthly_user_revenue AS m
    LEFT JOIN monthly_user_revenue AS n
        ON n.user_id = m.user_id
       AND n.payment_month = (m.payment_month + INTERVAL '1 month')::date
    -- Не рахуємо відвал за січень 2023: даних про цей місяць немає
    WHERE (m.payment_month + INTERVAL '1 month')::date
          <= (SELECT MAX(payment_month) FROM monthly_user_revenue)
),
all_rows AS (
    -- БЛОК 5. Склеюємо обидва набори рядків одну таблицю
    -- UNION ALL вертикально з'єднує рядки і не видаляє дублі
    SELECT * FROM paid_rows
    UNION ALL
    SELECT * FROM prev_rows
),
final_data AS (
    -- БЛОК 6. Додаємо мову і вік, групуємо: місяць x мова x вік
    -- Питання: як змінюються метрики в розрізі мови та віку?
    -- Техніка: JOIN профілю, CASE для підписів і вікових груп, агрегація SUM
    -- ::numeric(12,2) фіксує формат грошей: 2 знаки після коми
    SELECT
        a.payment_month,
        CASE u.language
            WHEN 'uk' THEN 'Українська'
            WHEN 'ru' THEN 'Російська'
            WHEN 'en' THEN 'Англійська'
            ELSE u.language
        END                                         AS language,
        -- Вікові групи підібрані за розподілом віку (пік 18-24)
        CASE
            WHEN u.age <= 17 THEN '14-17'
            WHEN u.age <= 24 THEN '18-24'
            WHEN u.age <= 30 THEN '25-30'
            ELSE '31+'
        END                                         AS age_group,
        u.age,
        SUM(a.paid_users)                           AS paid_users,
        SUM(a.mrr)::numeric(12,2)                   AS mrr,
        SUM(a.new_paid_users)                       AS new_paid_users,
        SUM(a.new_mrr)::numeric(12,2)               AS new_mrr,
        SUM(a.returned_users)                       AS returned_users,
        SUM(a.returned_mrr)::numeric(12,2)          AS returned_mrr,
        SUM(a.expansion_mrr)::numeric(12,2)         AS expansion_mrr,
        SUM(a.contraction_mrr)::numeric(12,2)       AS contraction_mrr,
        SUM(a.prev_paid_users)                      AS prev_paid_users,
        SUM(a.prev_mrr)::numeric(12,2)              AS prev_mrr,
        SUM(a.churned_users)                        AS churned_users,
        SUM(a.churned_revenue)::numeric(12,2)       AS churned_revenue
    FROM all_rows AS a
    JOIN project.games_paid_users AS u
        ON a.user_id = u.user_id
    GROUP BY 1, 2, 3, 4
)
-- БЛОК 7. Результат для Tableau (16 колонок)
SELECT *
FROM final_data
ORDER BY payment_month, language, age;
