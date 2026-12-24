-- | The Claude Code hooks. Claude Code runs @claude-collab hook EVENT@ with the
-- event as JSON on stdin. The session's ID says which agent it is.
module ClaudeCollab.Hook
  ( HookEvent(..)
  , runHook
  ) where

import Control.Monad (forM_, unless, when)
import Data.Aeson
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
import ClaudeCollab.Paths
import ClaudeCollab.Registry
import ClaudeCollab.Types

data HookEvent = SessionStart | Prompt | PreEdit | PostTool | SessionEnd
  deriving (Show, Eq)

data HookInput = HookInput
  { hiSession :: Text
  , hiFile    :: Maybe FilePath
  , hiCommand :: Maybe Text
  , hiEvent   :: Maybe Text
  , hiSubagent :: Bool  -- ^ in a subagent, which has its session's ID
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
    pure (HookInput session file (field "command") event (maybe False (const True) sub))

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
        Prompt       -> news hi hash "UserPromptSubmit"
        PostTool     -> do
          when (maybe False ("git commit" `T.isInfixOf`) (hiCommand hi)) $ releaseClean hash
          -- The same hook runs after a command that failed (PostToolUseFailure)
          news hi hash (fromMaybe "PostToolUse" (hiEvent hi))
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
news :: HookInput -> Text -> Text -> IO ()
news hi hash event = do
  reg <- readRegistry
  text <- takeNews hash (agentLabel hash reg) (maybe (const False) mentions (hiCommand hi)) (not (hiSubagent hi))
  forM_ text $ \t -> BL8.putStrLn $ encode $ object
    [ "hookSpecificOutput" .= object [ "hookEventName" .= event, "additionalContext" .= t ] ]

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
