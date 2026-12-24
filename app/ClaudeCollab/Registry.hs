module ClaudeCollab.Registry
  ( readRegistry
  , writeRegistry
  , modifyRegistry
  , resolveAgent
  , registerAgent
  , agentLabel
  , sessionHash
  , sessionName
  ) where

import Control.Exception (SomeException, try)
import Control.Monad (unless)
import Data.Aeson (eitherDecodeStrict', encode)
import qualified Data.ByteString as BS
import qualified Data.ByteString.Lazy as BL
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Map.Strict as Map
import Data.Time (getCurrentTime)
import System.Directory (createDirectoryIfMissing, renameFile)
import System.Environment (lookupEnv)
import System.FilePath ((<.>))

import ClaudeCollab.Board (postToBoard)
import ClaudeCollab.Lock
import ClaudeCollab.Types

-- | Read the registry, returning empty map if file doesn't exist or is invalid.
readRegistry :: IO Registry
readRegistry = do
  result <- try (retrying (BS.readFile registryPath)) :: IO (Either SomeException BS.ByteString)
  case result of
    Left _  -> return Map.empty
    Right bs ->
      case eitherDecodeStrict' bs of
        Left _  -> return Map.empty
        Right r -> return r

-- | Write the registry atomically via temp file + rename. To change it, use
-- 'modifyRegistry', which holds the lock.
writeRegistry :: Registry -> IO ()
writeRegistry reg = do
  let tmpPath = registryPath <.> "tmp"
  BL.writeFile tmpPath (encode reg)
  retrying (renameFile tmpPath registryPath)

-- | Read-modify-write the registry, one process at a time. The lock isn't
-- reentrant: don't nest calls.
modifyRegistry :: (Registry -> IO (Registry, a)) -> IO a
modifyRegistry f = do
  createDirectoryIfMissing True agentsBaseDir
  withMkdirLock registryLockDir 10.0 $ do
    reg <- readRegistry
    (reg', result) <- f reg
    writeRegistry reg'
    return result

-- | Register an agent. One that's already registered keeps its claims (a session
-- that is resumed or compacted starts again under the same ID) and its name. A
-- new one is announced on the board.
registerAgent :: Text -> Maybe Text -> IO ()
registerAgent hash mbName = do
  now <- getCurrentTime
  let fresh = AgentInfo now "active" Map.empty mbName
      again old = old { agentName = maybe mbName Just (agentName old) }
  known <- modifyRegistry $ \reg ->
    return (Map.alter (Just . maybe fresh again) hash reg, Map.member hash reg)
  unless known $ postToBoard (hash, fromMaybe hash mbName) "join" "joined"

-- | An agent's name, or its hash if it has none.
agentLabel :: Text -> Registry -> Text
agentLabel hash reg = fromMaybe hash (Map.lookup hash reg >>= agentName)

-- | The agent a Claude Code session is.
sessionHash :: Text -> Text
sessionHash = T.take 8

sessionName :: Text -> Text
sessionName hash = "agent-" <> hash

-- | Resolve a name-or-hash to a hash. If the input matches a registered
-- hash directly, return it. Otherwise search agent names for a match.
-- Returns the input unchanged if no match is found (commands will fail
-- with "agent not found" naturally).
--
-- "me" is the Claude Code session that runs the command, registered if needed.
resolveAgent :: Text -> IO Text
resolveAgent "me" = do
  session <- lookupEnv "CLAUDE_CODE_SESSION_ID"
  case session of
    Just s | not (null s) -> do
      let hash = sessionHash (T.pack s)
      registerAgent hash (Just (sessionName hash))
      return hash
    _ -> ioError (userError "\"me\" only works inside a Claude Code session (CLAUDE_CODE_SESSION_ID isn't set)")
resolveAgent nameOrHash = do
  reg <- readRegistry
  if Map.member nameOrHash reg
    then return nameOrHash
    else case [ h | (h, info) <- Map.toList reg
                  , agentName info == Just nameOrHash ] of
           (h:_) -> return h
           []    -> return nameOrHash
