-- | The Claude Code hooks. Claude Code runs @claude-collab hook EVENT@ with the
-- event as JSON on stdin. The session's ID says which agent it is.
module ClaudeCollab.Hook
  ( HookEvent(..)
  , runHook
  ) where

import Control.Monad (forM_, unless, when)
import Data.Aeson
import qualified Data.Aeson.KeyMap as KM
import Data.Aeson.Types (Parser, parseMaybe)
import qualified Data.ByteString.Lazy as BL
import qualified Data.ByteString.Lazy.Char8 as BL8
import qualified Data.Map.Strict as Map
import Data.Maybe (fromMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import System.Exit (ExitCode(..), exitWith)
import System.FilePath (isAbsolute)
import System.IO (hPutStrLn, stderr)

import ClaudeCollab.Board
import ClaudeCollab.Commands
import ClaudeCollab.Git
import ClaudeCollab.Memory
import ClaudeCollab.Paths
import ClaudeCollab.Registry
import ClaudeCollab.Types

data HookEvent = SessionStart | Prompt | PreEdit | PreShell | PostTool | SessionEnd
  deriving (Show, Eq)

data HookInput = HookInput
  { hiSession :: Text
  , hiFile    :: Maybe FilePath
  , hiCommand :: Maybe Text
  , hiEvent   :: Maybe Text
  , hiSubagent :: Bool  -- ^ in a subagent, which has its session's ID
  , hiInput   :: Object      -- ^ all of the tool's input
  , hiBox     :: Maybe Text  -- ^ the memory box we gave the command (it isn't in hiCommand)
  }

instance FromJSON HookInput where
  parseJSON = withObject "HookInput" $ \v -> do
    session <- v .: "session_id"
    tool <- v .:? "tool_input"
    let field k = tool >>= parseMaybe (withObject "tool_input" (.: k))
        file = case field "file_path" of
          Just f  -> Just f
          Nothing -> field "notebook_path"
    event <- v .:? "hook_event_name"
    sub <- v .:? "agent_id" :: Parser (Maybe Value)
    let (box, command) = maybe (Nothing, Nothing) (fmap Just . splitBox) (field "command")
        input = case tool of
          Just (Object o) -> o
          _               -> KM.empty
    pure (HookInput session file command event (maybe False (const True) sub) input box)

-- | Run a hook, from the repository's root. @cwd@ is where relative paths start.
runHook :: FilePath -> FilePath -> HookEvent -> IO ()
runHook root cwd event = do
  input <- BL.getContents
  case eitherDecode input of
    Left err -> do
      hPutStrLn stderr ("claude-collab: can't read the hook's input: " ++ err)
      exitWith (ExitFailure 1)
    Right hi -> do
      let hash = sessionHash (hiSession hi)
      case event of
        SessionStart -> sessionStart hash
        PreEdit      -> maybe (pure ()) (preEdit root cwd hash) (hiFile hi)
        PreShell     -> preShell hi hash
        Prompt       -> news hi hash "UserPromptSubmit" Nothing
        PostTool     -> do
          when (maybe False ("git commit" `T.isInfixOf`) (hiCommand hi)) $ releaseClean hash
          -- The same hook runs after a command that failed (PostToolUseFailure)
          over <- maybe (pure False) wentOver (hiBox hi)
          note <- if over then Just <$> tellStopped hi hash else pure Nothing
          news hi hash (fromMaybe "PostToolUse" (hiEvent hi)) note
        SessionEnd   -> removeAgent hash

-- | What this prints goes into the session's context.
sessionStart :: Text -> IO ()
sessionStart hash = do
  registerAgent hash (Just (sessionName hash))
  reg <- readRegistry
  let others = Map.delete hash reg
      me = T.unpack (agentLabel hash reg)
  putStrLn $ "claude-collab: you are " ++ me ++ " in this repository. Commit with"
    ++ " `claude-collab commit me -m \"message\"`, not with git commit."
  unless (Map.null others) $
    putStrLn $ "Other registered agents: "
      ++ T.unpack (T.intercalate ", " [ agentLabel h others | h <- Map.keys others ]) ++ "."
  takeNews hash (agentLabel hash reg) (const False) True >>= mapM_ (putStrLn . T.unpack)

-- | Look at what happened in git, and tell the session what's new on the board.
-- A subagent isn't told: its session would then never hear of it.
-- With @note@, something for this session alone comes first.
news :: HookInput -> Text -> Text -> Maybe Text -> IO ()
news hi hash event note = do
  reg <- readRegistry
  text <- takeNews hash (agentLabel hash reg) (maybe (const False) mentions (hiCommand hi)) (not (hiSubagent hi))
  forM_ (join' note text) $ \t -> BL8.putStrLn $ encode $ object
    [ "hookSpecificOutput" .= object [ "hookEventName" .= event, "additionalContext" .= t ] ]
  where join' a b = case (a, b) of
          (Just x, Just y) -> Just (x <> "\n" <> y)
          _                -> maybe b Just a

-- | Before a shell command: put it in a memory box, or turn it down when there's
-- no room. Nothing is said about whether it may run, so Claude Code's own
-- permissions decide on it as always.
preShell :: HookInput -> Text -> IO ()
preShell hi hash = forM_ (hiCommand hi) $ \command -> do
  reg <- readRegistry
  let name h | h == hash = "you"
             | otherwise = agentLabel h reg
      say fields = BL8.putStrLn $ encode $ object
        [ "hookSpecificOutput" .= object (("hookEventName" .= ("PreToolUse" :: Text)) : fields) ]
  verdict <- askForMemory hash name command
  case verdict of
    Free            -> pure ()
    Boxed box limit total -> say
      [ "updatedInput" .= KM.insert "command" (String (boxLine box limit total <> command)) (hiInput hi) ]
    TurnedDown why  -> say
      [ "permissionDecision" .= ("deny" :: Text), "permissionDecisionReason" .= ("claude-collab: " <> why) ]

-- | Something in this command's box was stopped: post it, and what to tell the session.
tellStopped :: HookInput -> Text -> IO Text
tellStopped hi hash = do
  reg <- readRegistry
  let what = T.unwords (T.words (fromMaybe "" (hiCommand hi)))
      short = if T.length what > 120 then T.take 119 what <> "…" else what
  postToBoard (hash, agentLabel hash reg) "memory" ("had a command stopped at its memory limit: " <> short)
  pure $ "claude-collab: part of this command was stopped because it went over its memory limit."
    <> " Make it use less, run it on another machine, or, if this computer has room for it,"
    <> " ask for more with a line in the command: # memory: 1200M"

-- | Claim the file, or stop the edit (exit code 2; stderr goes to the agent).
preEdit :: FilePath -> FilePath -> Text -> FilePath -> IO ()
preEdit root cwd hash file = do
  path <- toRepoPath root cwd file
  skip <- if isAbsolute path then pure True else gitIgnored path
  unless skip $ do
    registerAgent hash (Just (sessionName hash))
    result <- claimFiles hash [path] False
    case claimRejected result of
      [] -> pure ()
      ((_, holder):_) -> do
        hPutStrLn stderr $ "claude-collab: " ++ path ++ " is claimed by " ++ T.unpack holder
          ++ ", another agent in this repository, so this edit was stopped. Message them"
          ++ " to agree who changes what. Once agreed, share the file with"
          ++ " `claude-collab files claim me " ++ show path ++ " --shared` and edit again."
        exitWith (ExitFailure 2)

-- | After a plain git commit: let go of this agent's files that are now clean.
releaseClean :: Text -> IO ()
releaseClean hash = do
  status <- gitStatus
  case status of
    Left _      -> pure ()
    Right files -> do
      let dirty = map gfsPath files
          keep info = info
            { agentClaimed = Map.filterWithKey (\fp _ -> fp `elem` dirty) (agentClaimed info) }
      modifyRegistry $ \reg -> pure (Map.adjust keep hash reg, ())
