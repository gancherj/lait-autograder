-- The root of the `LaitAutograder` library.
--
-- `LaitAutograder.Runtime` is deliberately *not* imported here: it imports Lait,
-- which reserves `Int`/`Bool`/`String`/`Unit` as parser tokens.  Only the
-- generated grading file needs it; the driver does not.
import LaitAutograder.Schema
import LaitAutograder.Report
