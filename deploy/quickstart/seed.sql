-- Something to look at on the first screen.
--
-- Deliberately carries a column of each interesting kind: an email and a card
-- number the classifier should flag, a money amount that must stay exact, and
-- a timestamp that can serve as a watermark. An evaluator who runs the
-- classifier on this should see the product's actual opinion, not an empty
-- result over three integer columns.
CREATE TABLE customers (
    id           bigint PRIMARY KEY,
    full_name    text NOT NULL,
    email        text NOT NULL,
    card_number  text NOT NULL,
    balance      numeric(12,2) NOT NULL,
    updated_at   timestamptz NOT NULL DEFAULT now()
);

INSERT INTO customers (id, full_name, email, card_number, balance) VALUES
    (1, 'Ada Lovelace',   'ada@example.com',    '4111111111111111', 1042.55),
    (2, 'Alan Turing',    'alan@example.com',   '5500005555555559',  318.00),
    (3, 'Grace Hopper',   'grace@example.com',  '340000000000009',  9917.42),
    (4, 'Karen Sparck J', 'karen@example.com',  '6011000000000004',   0.01),
    (5, 'Edsger Dijkstra','edsger@example.com', '4111111111111111',  -25.10);
