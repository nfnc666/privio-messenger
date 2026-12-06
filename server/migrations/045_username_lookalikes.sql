-- Names that read as the same name.
--
-- A username is a-z, 0-9, dot and underscore, lowercased. That keeps out the
-- look-alikes that need Unicode — Cyrillic a for Latin a — and leaves the ones
-- that do not: paul.miller, paul_miller, paulmiller, pau1.miller and
-- paul.rniller were five different accounts and, on a phone, one person.
--
-- This is the form two names share when they would be mistaken for each
-- other: separators out, zero as o, one as l, "rn" as m, "vv" as w. A name is
-- refused at registration when an account or a held name already has its
-- form. It is the same function as `usernameSkeleton` in
-- `server/src/util/validate.ts`; `pentest_round7.test.ts` holds the two to
-- the same answers.
--
-- No column. The form is computed from the username the table already has and
-- indexed as an expression, so nothing new is stored about anybody.
--
-- Accounts that already collide stay as they are: taking a name away from
-- somebody is not this migration's to do. The rule applies from here on.
CREATE FUNCTION username_skeleton(name text) RETURNS text
    LANGUAGE sql IMMUTABLE PARALLEL SAFE STRICT
    RETURN replace(replace(translate(translate(name, '._', ''), '01', 'ol'), 'rn', 'm'), 'vv', 'w');

CREATE INDEX accounts_username_skeleton_idx ON accounts (username_skeleton(username));
