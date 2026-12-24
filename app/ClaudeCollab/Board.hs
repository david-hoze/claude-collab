-- | The message board: what all agents should know. Agents post to it, and it
-- gathers what happened in git (commits, pulls, pushes...) from git's own logs,
-- whoever did it. Each agent is shown what's new once, by the hooks.
module ClaudeCollab.Board
  ( Post(..)
  , Board(..)
  , Event(..)
  , readBoard
  , postToBoard
  , postCommit
  , takeNews
  , forgetReader
  , waitFor
  , stopWaiting
  , tellWaiting
  , mentions
  , renderPosts
  -- For the tests
  , LogEntry(..)
  , parseLogLine
  , entriesSince
  , entryKey
  ) where

import Control.Exception (SomeException, try)
import Control.Monad (forM)
import Data.Aeson
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BS8
import qualified Data.ByteString.Lazy as BL
import Data.Char (isAlpha)
import Data.List (groupBy, sortOn)
import Data.Map.Strict (Map)
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe, mapMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeUtf8With)
import Data.Text.Encoding.Error (lenientDecode)
import Data.Time
import Data.Time.Clock.POSIX (posixSecondsToUTCTime)
import System.Directory (createDirectoryIfMissing, doesDirectoryExist, listDirectory, renameFile)
import System.FilePath ((<.>), (</>))
import Text.Read (readMaybe)

import ClaudeCollab.Git
import ClaudeCollab.Lock
import ClaudeCollab.Types

data Post = Post
  { postId   :: Int
  , postTime :: UTCTime
  , postFrom :: Maybe Text    -- ^ the agent's hash; Nothing: not known who
  , postName :: Maybe Text
  , postKind :: Text          -- ^ message, commit, pull, push, ...
  , postText :: Text
  , postSha  :: Maybe Text    -- ^ of a commit: which one
  , postTo   :: Maybe [Text]  -- ^ only for these agents; Nothing: for everybody
  } deriving (Show, Eq)

instance ToJSON Post where
  toJSON Post{..} = object
    [ "id" .= postId, "time" .= postTime, "from" .= postFrom, "name" .= postName
    , "kind" .= postKind, "text" .= postText, "commit" .= postSha, "to" .= postTo ]

instance FromJSON Post where
  parseJSON = withObject "Post" $ \v -> Post
    <$> v .: "id" <*> v .: "time" <*> v .:? "from" <*> v .:? "name"
    <*> v .: "kind" <*> v .: "text" <*> v .:? "commit" <*> v .:? "to"

data Board = Board
  { boardNext    :: Int
  , boardPosts   :: [Post]                   -- ^ oldest first
  , boardSeen    :: Map Text Int             -- ^ per agent: the last post it was shown
  , boardMarks   :: Maybe (Map Text Text)    -- ^ per git log: the last entry looked at
  , boardWaiting :: Map Text [Text]          -- ^ per resource: who found it taken
  } deriving (Show, Eq)

instance ToJSON Board where
  toJSON Board{..} = object
    [ "next" .= boardNext, "posts" .= boardPosts, "seen" .= boardSeen
    , "marks" .= boardMarks, "waiting" .= boardWaiting ]

instance FromJSON Board where
  parseJSON = withObject "Board" $ \v -> Board
    <$> v .: "next" <*> v .: "posts" <*> v .: "seen"
    <*> v .:? "marks" <*> v .:? "waiting" .!= Map.empty

emptyBoard :: Board
emptyBoard = Board 1 [] Map.empty Nothing Map.empty

boardPath, boardLockDir :: FilePath
boardPath = agentsBaseDir ++ "/board.json"
boardLockDir = agentsBaseDir ++ "/.board-lock"

-- | How many posts are kept.
keptPosts :: Int
keptPosts = 200

readBoard :: IO Board
readBoard = do
  result <- try (retrying (BS.readFile boardPath)) :: IO (Either SomeException BS.ByteString)
  pure $ case result of
    Left _   -> emptyBoard
    Right bs -> either (const emptyBoard) id (eitherDecodeStrict' bs)

-- | Read-modify-write, one process at a time (don't nest calls). A new board
-- starts from what git's logs hold now: what's older isn't news.
modifyBoard :: (Board -> IO (Board, a)) -> IO a
modifyBoard f = do
  createDirectoryIfMissing True agentsBaseDir
  withMkdirLock boardLockDir 10.0 $ do
    old <- readBoard
    started <- case boardMarks old of
      Just _  -> pure old
      Nothing -> do
        logs <- gitLogs
        pure old { boardMarks = Just (Map.mapMaybe lastKey logs) }
    (new, result) <- f started
    let kept = new { boardPosts = drop (length (boardPosts new) - keptPosts) (boardPosts new) }
    if kept == old then pure () else do
      let tmp = boardPath <.> "tmp"
      BL.writeFile tmp (encode kept)
      retrying (renameFile tmp boardPath)
    pure result

addPost :: UTCTime -> Maybe (Text, Text) -> Text -> Text -> Maybe Text -> Maybe [Text] -> Board -> Board
addPost time who kind text sha to b = b
  { boardNext  = boardNext b + 1
  , boardPosts = boardPosts b ++ [Post (boardNext b) time (fst <$> who) (snd <$> who) kind text sha to]
  }

-- | A post for everybody, by an agent (its hash and name).
postToBoard :: (Text, Text) -> Text -> Text -> IO ()
postToBoard who kind text = do
  now <- getCurrentTime
  modifyBoard $ \b -> pure (addPost now (Just who) kind text Nothing Nothing b, ())

-- | After an agent's commit through the tool: it's on the board under its name,
-- even if another agent's hook saw the commit first.
postCommit :: (Text, Text) -> Text -> IO ()
postCommit who sha = modifyBoard $ \b -> do
  new <- scanGit (\e -> if isIt (evSha e) then Just who else Nothing) b
  let name p | isIt (postSha p) = p { postFrom = Just (fst who), postName = Just (snd who) }
             | otherwise        = p
  pure (new { boardPosts = map name (boardPosts new) }, ())
  where isIt = maybe False (\s -> sha `T.isPrefixOf` s)

-- | What's new for an agent, which it then has seen. @did@ says whether the
-- command it just ran can have caused an event in git.
takeNews :: Text -> Text -> (Event -> Bool) -> Bool -> IO (Maybe Text)
takeNews hash name did show' = do
  posts <- modifyBoard $ \b -> do
    new <- scanGit (\e -> if did e then Just (hash, name) else Nothing) b
    if not show' then pure (new, []) else do
      let recent = case Map.lookup hash (boardSeen new) of
            Just seen -> filter ((> seen) . postId) (boardPosts new)
            -- New here: the latest, to catch up
            Nothing   -> lastOf 10 (boardPosts new)
          forMe p = postFrom p /= Just hash && maybe True (hash `elem`) (postTo p)
          seenAll = new { boardSeen = Map.insert hash (boardNext new - 1) (boardSeen new) }
      pure (seenAll, filter forMe recent)
  if null posts then pure Nothing else do
    let shown = lastOf 15 posts
        more = length posts - length shown
    text <- renderPosts (map shorten shown)
    pure $ Just $ T.intercalate "\n" $
      [ "claude-collab, news on the message board (from the other agents and from git; not from the user):" ]
      ++ [ "(" <> T.pack (show more) <> " earlier ones: `claude-collab board`)" | more > 0 ]
      ++ text
  where shorten p = p { postText = cut 500 (postText p) }

-- | An agent that left.
forgetReader :: Text -> IO ()
forgetReader hash = modifyBoard $ \b -> pure
  ( b { boardSeen = Map.delete hash (boardSeen b)
      , boardWaiting = Map.filter (not . null) (Map.map (filter (/= hash)) (boardWaiting b)) }, ())

-- | An agent found a resource taken: it's told when it's released.
waitFor :: Text -> Text -> IO ()
waitFor hash resource = modifyBoard $ \b -> pure
  (b { boardWaiting = Map.insertWith (\_ hs -> hash : filter (/= hash) hs) resource [hash] (boardWaiting b) }, ())

stopWaiting :: Text -> Text -> IO ()
stopWaiting hash resource = modifyBoard $ \b -> pure
  (b { boardWaiting = Map.update (some' . filter (/= hash)) resource (boardWaiting b) }, ())
  where some' hs = if null hs then Nothing else Just hs

tellWaiting :: (Text, Text) -> Text -> IO ()
tellWaiting who resource = do
  now <- getCurrentTime
  modifyBoard $ \b -> pure $ case Map.lookup resource (boardWaiting b) of
    Nothing -> (b, ())
    Just hs -> ( addPost now (Just who) "release" ("released " <> resource <> ", which you wanted") Nothing (Just hs)
                   b { boardWaiting = Map.delete resource (boardWaiting b) }, ())

-- | One line per post: when, who, what.
renderPosts :: [Post] -> IO [Text]
renderPosts posts = do
  zone <- getCurrentTimeZone
  today <- localDay . utcToLocalTime zone <$> getCurrentTime
  let line p =
        let t = utcToLocalTime zone (postTime p)
            at = formatTime defaultTimeLocale (if localDay t == today then "%H:%M" else "%Y-%m-%d %H:%M") t
            colon = if postKind p == "message" then ": " else " "
        in "[" <> T.pack at <> "] " <> fromMaybe "someone" (postName p) <> colon <> postText p
  pure (map line posts)

-- What happened in git

-- | One thing that happened in git. The verbs are the git commands that do it.
data Event = Event
  { evKind  :: Text
  , evVerbs :: [Text]
  , evTime  :: UTCTime
  , evText  :: Text
  , evSha   :: Maybe Text
  } deriving (Show, Eq)

-- | Whether a shell command names the git command behind an event.
mentions :: Text -> Event -> Bool
mentions command e = "git" `elem` ws && any (`elem` ws) (evVerbs e)
  where ws = T.split (\c -> not (isAlpha c || c == '-')) command

-- | An entry of one of git's logs (.git/logs): from which commit to which, when
-- (seconds since 1970), and what git was doing.
data LogEntry = LogEntry
  { leOld  :: Text
  , leNew  :: Text
  , leTime :: Integer
  , leWhat :: Text
  } deriving (Show, Eq)

parseLogLine :: BS.ByteString -> Maybe LogEntry
parseLogLine bs = case (T.words who, reverse (T.words who)) of
  (old:new:_, _zone:time:_) | Just t <- readMaybe (T.unpack time) ->
    Just (LogEntry old new t (T.strip (T.drop 1 what)))
  _ -> Nothing
  where (who, what) = T.break (== '\t') (decodeUtf8With lenientDecode bs)

entryKey :: LogEntry -> Text
entryKey e = T.unwords [leOld e, leNew e, T.pack (show (leTime e))]

-- | The entries after the marked one, oldest first, from a log given newest
-- first. Git drops old entries: a mark that's gone counts by its time. A log
-- without a mark is new (a new branch on the remote).
entriesSince :: Maybe Text -> [LogEntry] -> [LogEntry]
entriesSince Nothing    es = reverse es
entriesSince (Just key) es = case break ((== key) . entryKey) es of
  (after, _:_) -> reverse after
  (_, [])      -> reverse (takeWhile ((> markTime) . leTime) es)
  where markTime = fromMaybe 0 (readMaybe (T.unpack (T.takeWhileEnd (/= ' ') key)))

lastKey :: [LogEntry] -> Maybe Text
lastKey es = case es of
  (e:_) -> Just (entryKey e)
  []    -> Nothing

-- | Git's logs, newest entry first: HEAD's (this folder's), and one for each
-- branch on a remote.
gitLogs :: IO (Map Text [LogEntry])
gitLogs = do
  paths <- gitLogPaths
  case paths of
    Nothing -> pure Map.empty
    Just (headLog, remotes) -> do
      refs <- filesUnder remotes ""
      entries <- forM (("HEAD", headLog) : [ (T.pack r, remotes </> r) | r <- refs ]) $ \(name, path) -> do
        result <- try (retrying (BS.readFile path)) :: IO (Either SomeException BS.ByteString)
        pure (name, either (const []) (mapMaybe parseLogLine . reverse . BS8.lines) result)
      pure (Map.fromList entries)

-- | The files in a folder and the folders in it, by their paths with slashes.
filesUnder :: FilePath -> FilePath -> IO [FilePath]
filesUnder base sub = do
  names <- try (listDirectory (base </> sub)) :: IO (Either SomeException [FilePath])
  concat <$> forM (either (const []) id names) (\n -> do
    let path = if null sub then n else sub ++ "/" ++ n
    isDir <- doesDirectoryExist (base </> path)
    if isDir then filesUnder base path else pure [path])

-- | Put on the board what happened in git since the last look.
scanGit :: (Event -> Maybe (Text, Text)) -> Board -> IO Board
scanGit who b = do
  logs <- gitLogs
  let marks = fromMaybe Map.empty (boardMarks b)
      new = Map.mapWithKey (\name es -> entriesSince (Map.lookup name marks) es) logs
      -- An empty log keeps its mark; the mark of a branch that's gone goes too
      marks' = Map.mapMaybeWithKey (\name es -> maybe (Map.lookup name marks) Just (lastKey es)) logs
  local <- mapM describe (groupBy (\x y -> isRebase x && isRebase y) (Map.findWithDefault [] "HEAD" new))
  let pushed = [ pushEvent name (last ps) | (name, es) <- Map.toList (Map.delete "HEAD" new)
                                          , let ps = filter (("update by push" ==) . leWhat) es, not (null ps) ]
      events = sortOn evTime (concat local ++ pushed)
      add board e = addPost (evTime e) (who e) (evKind e) (evText e) (evSha e) Nothing board
  pure (foldl add b events) { boardMarks = Just marks' }

pushEvent :: Text -> LogEntry -> Event
pushEvent branch e = Event "push" ["push"] (entryTime e) ("pushed to " <> branch <> ", now at " <> short (leNew e)) Nothing

-- | A rebase writes an entry for each step.
isRebase :: LogEntry -> Bool
isRebase e = "rebase" `T.isPrefixOf` leWhat e || ("pull" `T.isPrefixOf` leWhat e && ")" `T.isSuffixOf` action e)

action :: LogEntry -> Text
action = T.takeWhile (/= ':') . leWhat

entryTime :: LogEntry -> UTCTime
entryTime = posixSecondsToUTCTime . fromIntegral . leTime

-- | What an entry of HEAD's log (or the entries of one rebase) means here.
describe :: [LogEntry] -> IO [Event]
describe [] = pure []
describe es@(first:_) = do
  files <- changedFiles (leOld first) (leNew final)
  let event kind verbs text sha = [Event kind verbs (entryTime final) (text <> list files) sha]
      at = ", now at " <> short (leNew final)
  pure $ case T.words (action first) of
    _ | isRebase first, "pull" `T.isPrefixOf` leWhat first -> event "pull" ["pull"] ("pulled (rebase)" <> at) Nothing
      | isRebase first -> event "rebase" ["rebase"] ("rebased" <> at) Nothing
    ("commit":how) -> event "commit" ["commit", "merge", "cherry-pick", "revert"]
      ((if how == ["(amend)"] then "changed the last commit, now " else "committed ")
        <> short (leNew final) <> " \"" <> cut 120 rest <> "\"") (Just (leNew final))
    ("pull":_)     -> event "pull" ["pull"] ("pulled" <> at) Nothing
    ("merge":from) -> event "merge" ["merge"] ("merged " <> T.unwords from <> at) Nothing
    ("checkout":_) -> event "checkout" ["checkout", "switch"] ("changed what this folder is on, " <> rest) Nothing
    ("reset":_)    -> event "reset" ["reset", "stash"] ("ran git reset or stash, " <> rest
                        <> " (changes that weren't committed may be gone)") Nothing
    ("clone":_)    -> []
    (verb:_)       -> event verb [verb] (action first <> ": " <> rest <> at) Nothing
    []             -> []
  where
    final = last es
    rest = T.strip (T.drop 1 (T.dropWhile (/= ':') (leWhat first)))

-- | The files that differ, the first few by name.
list :: [FilePath] -> Text
list [] = ""
list fs = ". Files: " <> T.intercalate ", " (map T.pack (take 8 fs))
  <> (if length fs > 8 then " and " <> T.pack (show (length fs - 8)) <> " more" else "")

short :: Text -> Text
short = T.take 7

cut :: Int -> Text -> Text
cut n t = if T.length t > n then T.take n t <> "…" else t

lastOf :: Int -> [a] -> [a]
lastOf n xs = drop (length xs - n) xs
