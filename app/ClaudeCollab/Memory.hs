-- | A memory limit for the agents' shell commands. Before a command, the hook
-- looks whether there's memory for it and puts a line in front of it
-- (@claude-collab box ...@) that moves the command's own shell into a box: a
-- systemd scope with a limit. A command that needs more is stopped alone,
-- instead of the system closing whole terminals with the agents in them.
--
-- Only commands known to need little go without ('isLight'). Works on Linux
-- with systemd; elsewhere nothing happens.
module ClaudeCollab.Memory
  ( MemorySettings(..)
  , defaultMemorySettings
  , readMemorySettings
  , cmdConfig
  , isLight
  , memoryAsked
  , BoxUse(..)
  , growth
  , missing
  , Verdict(..)
  , askForMemory
  , boxLine
  , splitBox
  , wentOver
  , cmdBox
  ) where

import Control.Concurrent (threadDelay)
import Control.Exception (IOException, SomeException, evaluate, try)
import Control.Monad (unless, when)
import Data.Aeson
import Data.Aeson.Encode.Pretty (encodePretty)
import qualified Data.ByteString.Lazy.Char8 as BL8
import qualified Data.ByteString as BS
import Data.Char (isAlphaNum, isDigit, isSpace)
import Data.List (find, isPrefixOf, isSuffixOf)
import Data.Maybe (catMaybes, fromMaybe, isJust, listToMaybe, mapMaybe)
import Data.Set (Set)
import qualified Data.Set as Set
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import Data.Time (UTCTime, diffUTCTime, getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import System.Directory (doesDirectoryExist, findExecutable, getModificationTime, listDirectory)
import System.Environment (lookupEnv)
import System.Exit (ExitCode(..), exitWith)
import System.FilePath ((</>))
import System.IO (hPutStrLn, stderr)
import System.Process (readProcessWithExitCode)
import Text.Read (readMaybe)

import ClaudeCollab.Config

-- | In MB. An option of the user's own (@memory_limit@ in ClaudeCollab.Config),
-- which may leave any of them out.
data MemorySettings = MemorySettings
  { memOn    :: Bool
  , memLimit :: Int        -- ^ the most one command gets, unless it asks for more
  , memStart :: Int        -- ^ what must be free for a command to start
  , memTotal :: Maybe Int  -- ^ the most all commands get together (nothing: 60% of the computer's)
  , memWait  :: Int        -- ^ seconds to wait for memory before a command is turned down
  , memLight :: [Text]     -- ^ more commands that need little: "tool", or "tool subcommand"
  } deriving (Show, Eq)

instance ToJSON MemorySettings where
  toJSON MemorySettings{..} = object
    [ "on" .= memOn, "limit_mb" .= memLimit, "start_mb" .= memStart, "total_mb" .= memTotal
    , "wait_seconds" .= memWait, "light" .= memLight ]

instance FromJSON MemorySettings where
  parseJSON = withObject "MemorySettings" $ \v -> MemorySettings
    <$> v .:? "on" .!= memOn d
    <*> v .:? "limit_mb" .!= memLimit d
    <*> v .:? "start_mb" .!= memStart d
    <*> v .:? "total_mb"
    <*> v .:? "wait_seconds" .!= memWait d
    <*> v .:? "light" .!= memLight d
    where d = defaultMemorySettings

defaultMemorySettings :: MemorySettings
defaultMemorySettings = MemorySettings False 800 400 Nothing 30 []

-- | Off, unless the user turned it on. Also when their file can't be read.
readMemorySettings :: IO MemorySettings
readMemorySettings = do
  option <- readOption "memory_limit"
  case option of
    Right settings -> pure (fromMaybe defaultMemorySettings settings)
    Left err       -> do
      hPutStrLn stderr ("claude-collab: there are no memory limits now: " ++ err)
      pure defaultMemorySettings

-- | Show the user's options, or turn the memory limit on or off. The other
-- settings stay as they are.
cmdConfig :: Maybe Bool -> IO ()
cmdConfig change = do
  option <- readOption "memory_limit"
  result <- case (option, change) of
    (Left err, _)              -> pure (Left err)
    (Right old, Nothing)       -> pure (Right (fromMaybe defaultMemorySettings old))
    (Right old, Just on)       -> do
      let new = (fromMaybe defaultMemorySettings old) { memOn = on }
      fmap (const new) <$> writeOption "memory_limit" new
  path <- configPath
  case result of
    Right s  -> BL8.putStrLn $ encodePretty $ object ["file" .= path, "memory_limit" .= s]
    Left err -> do
      BL8.putStrLn $ encode $ object ["ok" .= False, "error" .= err]
      exitWith (ExitFailure 1)

-- ---------------------------------------------------------------------------
-- Which commands need little

-- | Is every command in this shell line on the list? Anything we can't be sure
-- of (a substitution, a subshell, a here-document, a variable as the command)
-- is not.
isLight :: [Text] -> Text -> Bool
isLight more line = maybe False (all light) (simpleCommands line)
  where
    extra = map T.words more
    light ws = case dropWhile isAssignment (dropWhile (`Set.member` keywords) ws) of
      []         -> True
      (c : args) -> any (`isPrefixOf` (c : args)) extra || lightCommand c args
    isAssignment w = case T.breakOn "=" w of
      (name, rest) -> not (T.null rest) && not (T.null name) && not (isDigit (T.head name))
                      && T.all (\ch -> isAlphaNum ch || ch == '_') name

lightCommand :: Text -> [Text] -> Bool
lightCommand "git" args = case dropOptions args of
  (sub : _) -> sub `Set.member` gitLight
  []        -> True
  where
    dropOptions ("-C" : _ : rest)       = dropOptions rest
    dropOptions ("--no-pager" : rest)   = dropOptions rest
    dropOptions rest                    = rest
lightCommand "find" args = not (any (`elem` ["-exec", "-execdir", "-ok", "-okdir"]) args)
lightCommand c _ = c `Set.member` lightCommands

keywords, lightCommands, gitLight :: Set Text
keywords = Set.fromList ["if", "then", "else", "elif", "while", "until", "do", "!", "{"]
lightCommands = Set.fromList $ T.words
  ": [ [[ basename cat cd chmod claude-collab cp cut date df dirname done du echo exit export false fi file for \
  \free grep head hostname id kill ln ls mkdir mv pgrep printf ps pwd read readlink realpath rm rmdir sed seq sleep \
  \stat tail tee test touch tr true type uname unset uptime wait wc which whoami }"
gitLight = Set.fromList $ T.words
  "add branch config diff log ls-files mv remote restore rev-parse rm show status tag"

-- | The words of each command in a shell line, without quotes and redirections;
-- nothing when there's more in it than plain commands.
simpleCommands :: Text -> Maybe [[Text]]
simpleCommands = go [] [] Nothing . T.unpack
  where
    -- done: finished commands; ws: this one's words; w: the word being read, backwards
    go :: [[Text]] -> [Text] -> Maybe String -> String -> Maybe [[Text]]
    go done ws w input = case input of
      []                      -> Just (reverse (endCommand done (endWord ws w)))
      '\\' : '\n' : r         -> go done ws w r
      '\\' : c : r            -> go done ws (add c w) r
      '\'' : r                -> case break (== '\'') r of
                                   (q, _ : r') -> go done ws (addAll q w) r'
                                   _           -> Nothing
      '"' : r                 -> quoted done ws (addAll "" w) r
      '`' : _                 -> Nothing
      '$' : c : _ | c `elem` ("('\"" :: String) -> Nothing
      '(' : _                 -> Nothing
      ')' : _                 -> Nothing
      '<' : '<' : _           -> Nothing
      '#' : r | w == Nothing  -> go done ws Nothing (dropWhile (/= '\n') r)
      '&' : '>' : r           -> redirect done (endWord ws w) (dropWhile (== '>') r)
      c : r
        | c == '>' || c == '<' -> redirect done (endWord ws (number w)) (dropWhile (`elem` (">|" :: String)) r)
        | c `elem` ("\n;|&" :: String) -> go (endCommand done (endWord ws w)) [] Nothing r
        | isSpace c           -> go done (endWord ws w) Nothing r
        | otherwise           -> go done ws (add c w) r

    quoted done ws w input = case input of
      '"' : r                 -> go done ws w r
      '\\' : c : r            -> quoted done ws (add c w) r
      '`' : _                 -> Nothing
      '$' : '(' : _           -> Nothing
      c : r                   -> quoted done ws (add c w) r
      []                      -> Nothing

    -- After > or <: "&1", or a file, which may be quoted. ">(" and "<(" run a command.
    redirect done ws input = case input of
      '&' : r -> go done ws Nothing (dropWhile (\c -> isDigit c || c == '-') r)
      '(' : _ -> Nothing
      _       -> target done ws (dropWhile (`elem` (" \t" :: String)) input)
    target done ws input = case input of
      '"' : r  -> case break (== '"') r of
                    (q, _ : r') | not (any (`elem` ("`(" :: String)) q) -> target done ws r'
                    _ -> Nothing
      '\'' : r -> case break (== '\'') r of
                    (_, _ : r') -> target done ws r'
                    _           -> Nothing
      c : r | c `elem` ("`()" :: String)                       -> Nothing
            | isSpace c || c `elem` (";|&<>" :: String)        -> go done ws Nothing input
            | otherwise                                        -> target done ws r
      []       -> go done ws Nothing []

    add c w = Just (c : fromMaybe "" w)
    addAll q w = Just (reverse q ++ fromMaybe "" w)
    -- The 2 of "2>" isn't a word.
    number (Just n) | not (null n), all isDigit n = Nothing
    number w = w
    endWord ws = maybe ws ((: ws) . T.pack . reverse)
    endCommand done [] = done
    endCommand done ws = reverse ws : done

-- | A command asks for its own limit with a line of its own: @# memory: 1200M@ (or 2G).
memoryAsked :: Text -> Maybe Int
memoryAsked = listToMaybe . mapMaybe (asked . T.strip) . T.lines
  where
    asked l = do
      rest <- T.stripPrefix "#" l >>= T.stripPrefix "memory:" . T.toLower . T.strip
      let (n, unit) = T.span isDigit (T.strip rest)
      mb <- readMaybe (T.unpack n)
      case T.strip unit of
        u | u `elem` ["", "m", "mb"] -> Just mb
          | u `elem` ["g", "gb"]     -> Just (mb * 1024)
        _                            -> Nothing

-- ---------------------------------------------------------------------------
-- Is there room

-- | A running box: whose, its limit, what it uses now (MB), and for how long it runs (seconds).
data BoxUse = BoxUse
  { boxAgent :: Text
  , boxLimit :: Int
  , boxUsed  :: Int
  , boxAge   :: Double
  } deriving (Show, Eq)

-- | How much more a box may soon take: a new one what every command is given to
-- start with (or what it asked for), an old one as much as it has already.
growth :: MemorySettings -> BoxUse -> Int
growth MemorySettings{..} BoxUse{..} = max 0 (min (boxLimit - boxUsed) (if boxAge < 30 then max fresh boxUsed else boxUsed))
  where fresh = (if boxLimit > memLimit then boxLimit else memStart) - boxUsed

-- | MB missing for a command that needs @need@, with @free@ MB free on the
-- computer and at most @total@ for all boxes. 0 or less: it can start.
missing :: MemorySettings -> Int -> Int -> [BoxUse] -> Int -> Int
missing s free total boxes need = need - (min free (total - sum (map boxUsed boxes)) - sum (map (growth s) boxes))

data Verdict
  = Free                    -- ^ Without a box: a light command, or this computer can't
  | Boxed Text Int Int      -- ^ The box's name, its limit, and all boxes' limit
  | TurnedDown Text
  deriving (Show, Eq)

-- | Look at a command that's about to run, and wait a little if there's no room.
-- @name@ says who an agent is.
askForMemory :: Text -> (Text -> Text) -> Text -> IO Verdict
askForMemory hash name command = do
  s <- readMemorySettings
  if not (memOn s) || isLight (memLight s) command then pure Free else do
    place <- findPlace
    case place of
      Nothing -> pure Free
      Just p  -> do
        (whole, _) <- readFree p
        let total = fromMaybe (whole * 6 `div` 10) (memTotal s)
            asked = memoryAsked command
            limit = min total (fromMaybe (memLimit s) asked)
            need  = min limit (fromMaybe (memStart s) asked)
        case asked of
          Just mb | mb > total -> pure $ TurnedDown $ "This command asks for " <> mbs mb <> " of memory, and all agents' commands together get "
            <> mbs total <> " on this computer. Make it smaller, or run it on another machine."
          _ -> wait s p total limit need (min 50 (memWait s))      -- Claude Code gives a hook a minute
  where
    wait s p total limit need left = do
      (_, free) <- readFree p
      boxes <- readBoxes p
      let short = missing s free total boxes need
      if short <= 0
        then do
          now <- getPOSIXTime
          pure (Boxed ("claudecollab-" <> hash <> "-" <> T.pack (show (floor (now * 1000) :: Integer))) limit total)
        else if left <= 0 then pure (TurnedDown (sorry need free boxes)) else do
          threadDelay 1000000
          wait s p total limit need (left - 1)
    sorry need free boxes = "Not started, to keep the computer from running out of memory: it needs " <> mbs need <> " free. Free now: " <> mbs free <> "."
      <> (if null boxes then "" else " Running: " <> T.intercalate ", " [ name (boxAgent b) <> " with " <> mbs (boxUsed b) <> " (up to " <> mbs (boxLimit b) <> ")" | b <- boxes ] <> ".")
      <> " Do something light meanwhile and try again later, or run it on another machine. If it needs less, say so in a line of the command: # memory: 100M"
    mbs n = T.pack (show n) <> " MB"

-- | The line in front of a command.
boxLine :: Text -> Int -> Int -> Text
boxLine box limit total = T.unwords ["claude-collab box", box, T.pack (show limit), T.pack (show total)] <> "\n"

-- | A command as the agent wrote it, and the box we gave it.
splitBox :: Text -> (Maybe Text, Text)
splitBox command = case T.stripPrefix "claude-collab box claudecollab-" command of
  Just rest | (line, own) <- T.breakOn "\n" rest, not (T.null own), (box : _) <- T.words line
    -> (Just ("claudecollab-" <> box), T.drop 1 own)
  _ -> (Nothing, command)

-- ---------------------------------------------------------------------------
-- The system's side

-- | Where the numbers are: the memory's file, and the folder of the boxes.
data Place = Place FilePath FilePath

-- | Nothing where there are no boxes: no Linux, or no systemd for the user.
-- The tests give a folder of their own.
findPlace :: IO (Maybe Place)
findPlace = do
  test <- lookupEnv "CLAUDE_COLLAB_MEMORY_TEST"
  case test of
    Just dir -> pure (Just (Place (dir </> "meminfo") (dir </> "boxes")))
    Nothing  -> do
      groups <- readText "/proc/self/cgroup"
      tool <- findExecutable "busctl"
      case userManager =<< groups of
        Just dir | isJust tool -> do
          there <- doesDirectoryExist ("/sys/fs/cgroup" ++ dir)
          pure (if there then Just (Place "/proc/meminfo" ("/sys/fs/cgroup" ++ dir </> slice)) else Nothing)
        _ -> pure Nothing
  where
    -- "0::/user.slice/user-1000.slice/user@1000.service/app.slice/..." up to the user's own part
    userManager groups = do
      path <- find ("0::" `T.isPrefixOf`) (T.lines groups)
      let (before, after) = break ("user@" `T.isPrefixOf`) (T.splitOn "/" (T.drop 3 path))
      u <- listToMaybe after
      pure (T.unpack (T.intercalate "/" (before ++ [u])))

slice :: FilePath
slice = "claudecollab.slice"

-- | The computer's memory, and what's free of it, in MB.
readFree :: Place -> IO (Int, Int)
readFree (Place info _) = do
  content <- fromMaybe "" <$> readText info
  let get key = listToMaybe [ n `div` 1024 | (k : v : _) <- map T.words (T.lines content), k == key, Just n <- [readMaybe (T.unpack v)] ]
  -- A number we can't read stops nobody.
  pure (fromMaybe (1024 * 1024) (get "MemTotal:"), fromMaybe (1024 * 1024) (get "MemAvailable:"))

readBoxes :: Place -> IO [BoxUse]
readBoxes (Place _ dir) = do
  names <- try (listDirectory dir) :: IO (Either IOException [FilePath])
  now <- getCurrentTime
  catMaybes <$> mapM (box now) [ n | n <- either (const []) id names, "claudecollab-" `isPrefixOf` n, ".scope" `isSuffixOf` n ]
  where
    -- One that ends while we look is left out.
    box now n = do
      limit <- readText (dir </> n </> "memory.max")
      stat <- readText (dir </> n </> "memory.stat")
      began <- try (getModificationTime (dir </> n)) :: IO (Either IOException UTCTime)
      pure $ case (limit >>= number, stat, began) of
        (Just l, Just st, Right t) -> Just (BoxUse (T.takeWhile (/= '-') (T.drop 13 (T.pack n))) (mb l)
          (mb (sum [ v | (k : w : _) <- map T.words (T.lines st), k `elem` ["anon", "shmem"], Just v <- [number w] ])) (realToFrac (diffUTCTime now t)))
        _ -> Nothing
    number = readMaybe . T.unpack . T.strip :: Text -> Maybe Integer
    mb v = fromIntegral (v `div` 1048576)

readText :: FilePath -> IO (Maybe Text)
readText path = either (\(_ :: IOException) -> Nothing) (Just . decodeUtf8With lenientDecode) <$> try (BS.readFile path)

-- | Was something in the box stopped for its memory? The system's log knows it.
wentOver :: Text -> IO Bool
wentOver box = do
  result <- try (readProcessWithExitCode "journalctl" ["--user", "-u", T.unpack box ++ ".scope", "-n", "20", "-o", "cat", "--no-pager"] "" >>= \r -> evaluate r)
  pure $ case result of
    Right (_, out, _)            -> "OOM killer" `T.isInfixOf` T.pack out
    Left (_ :: SomeException) -> False

-- | Move the shell that runs us into a new box. Whatever goes wrong, the command
-- still runs, only without a limit.
cmdBox :: Text -> Int -> Int -> IO ()
cmdBox box limit total = do
  stat <- readText "/proc/self/stat"
  case stat >>= parent of
    Nothing    -> failed "there's no /proc"
    Just shell -> do
      let unit = T.unpack box ++ ".scope"
      (code, _, err) <- busctl $
        [ "StartTransientUnit", "ssa(sv)a(sa(sv))", unit, "fail", "6"
        , "PIDs", "au", "1", T.unpack shell
        , "MemoryMax", "t", bytes limit
        , "MemorySwapMax", "t", "0"
        , "OOMPolicy", "s", "continue"
        , "CollectMode", "s", "inactive-or-failed"
        , "Slice", "s", slice, "0" ]
      if code /= ExitSuccess then failed err else do
        -- The system moves the shell a moment later.
        moved <- waitUntil (50 :: Int) ((maybe False (T.pack unit `T.isInfixOf`)) <$> readText ("/proc/" ++ T.unpack shell ++ "/cgroup"))
        unless moved $ failed "the shell wasn't moved"
        place <- findPlace
        now <- maybe (pure Nothing) (\(Place _ dir) -> readText (dir </> "memory.max")) place
        when (moved && fmap T.strip now /= Just (T.pack (bytes total))) $ do
          _ <- busctl ["SetUnitProperties", "sba(sv)", slice, "true", "1", "MemoryMax", "t", bytes total]
          pure ()
  where
    bytes mb = show (toInteger mb * 1048576)
    failed why = hPutStrLn stderr ("claude-collab: this command has no memory limit: " ++ why)
    busctl args = do
      r <- try (readProcessWithExitCode "busctl" (["--user", "--quiet", "call", "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager"] ++ args) "")
      pure $ case r of
        Right x                       -> x
        Left (e :: IOException) -> (ExitFailure 1, "", show e)
    -- "123 (name) S 456 ...": the name may hold anything, so from the last bracket on
    parent s = case T.words (snd (T.breakOnEnd ")" s)) of
      (_ : p : _) -> Just p
      _           -> Nothing
    waitUntil 0 _ = pure False
    waitUntil n check = check >>= \ok -> if ok then pure True else threadDelay 10000 >> waitUntil (n - 1) check
