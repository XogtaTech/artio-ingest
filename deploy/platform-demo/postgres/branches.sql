-- The branch lookup: one row per branch code the customer profile and the
-- card feed both carry.
DROP TABLE IF EXISTS branch;
CREATE TABLE branch (
  branch_code   varchar(5)  PRIMARY KEY,
  branch_name   text        NOT NULL,
  region        text        NOT NULL,
  province      char(2)     NOT NULL,
  city          text        NOT NULL,
  address       text        NOT NULL,
  postal_cd     varchar(7)  NOT NULL,
  manager_name  text        NOT NULL,
  manager_email text        NOT NULL,
  phone         varchar(14) NOT NULL,
  opened_on     date        NOT NULL,
  branch_type   text        NOT NULL,
  timezone      text        NOT NULL,
  status        text        NOT NULL DEFAULT 'OPEN'
);
INSERT INTO branch
SELECT 'BR' || lpad(g::text, 3, '0'),
       c.city || ' ' || (ARRAY['Main','North','South','East','West','Central','Harbour','Airport','University','Downtown'])[1 + g % 10] || ' Branch',
       c.region, c.prov, c.city,
       (100 + g * 37) || ' ' || (ARRAY['King','Queen','Main','Bay','Front','Wellington'])[1 + g % 6] || ' St',
       chr(65 + g % 26) || (g % 10) || chr(65 + (g * 7) % 26) || ' ' || (g % 10) || chr(65 + (g * 3) % 26) || ((g * 7) % 10),
       (ARRAY['A. Tremblay','B. Singh','C. Nguyen','D. Patel','E. Gagnon','F. Chen','G. Ali','H. Kim','I. Rossi','J. Okafor'])[1 + g % 10],
       'manager.br' || lpad(g::text, 3, '0') || '@example.com',
       '1-' || (200 + g) || '-555-' || lpad(((g * 131) % 10000)::text, 4, '0'),
       date '1990-01-01' + (g * 197) % 12000,
       (ARRAY['FULL-SERVICE','FULL-SERVICE','KIOSK','BUSINESS'])[1 + g % 4],
       c.tz,
       CASE WHEN g % 20 = 0 THEN 'RENOVATING' ELSE 'OPEN' END
FROM generate_series(1, 60) g
JOIN LATERAL (
  SELECT * FROM (VALUES
    ('Toronto','ON','Central','America/Toronto'), ('Montreal','QC','Quebec','America/Toronto'),
    ('Vancouver','BC','Pacific','America/Vancouver'), ('Calgary','AB','Prairies','America/Edmonton'),
    ('Ottawa','ON','Central','America/Toronto'), ('Halifax','NS','Atlantic','America/Halifax'),
    ('Edmonton','AB','Prairies','America/Edmonton'), ('Winnipeg','MB','Prairies','America/Winnipeg')
  ) v(city, prov, region, tz) OFFSET (g % 8) LIMIT 1
) c ON true;
SELECT count(*) AS branches, count(DISTINCT region) AS regions FROM branch;
