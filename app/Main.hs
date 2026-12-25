module Main where

import Data.Text (Text)
import qualified Data.Text as T
import Options.Applicative
import System.Exit (exitWith, ExitCode(..))
import Control.Exception (Handler(..), SomeException, catches, displayException, throwIO)
import Data.Aeson (encode, object, (.=))
import qualified Data.ByteString.Lazy.Char8 as BL8
import Data.Version (showVersion)
import GHC.IO.Encoding (setFileSystemEncoding, setLocaleEncoding, utf8)
import System.Directory (getCurrentDirectory, setCurrentDirectory)
import System.Environment (lookupEnv)
import System.IO (hSetEncoding, stderr, stdout)

import ClaudeCollab.Commands
import ClaudeCollab.Hook
import ClaudeCollab.Install (cmdInstall)
import ClaudeCollab.Memory (cmdBox, cmdConfig)
import ClaudeCollab.Paths
import ClaudeCollab.Registry (resolveAgent)
import Paths_claude_collab (version)

data Command
  = Init (Maybe Text) (Maybe Text)
  | FilesClaim Text [FilePath] Bool
  | FilesUnclaim Text [FilePath]
  | FilesStatus
  | CommitCmd Text Text
  | ReserveCmd Text Text (Maybe Int) Int Bool
  | ReleaseCmd Text Text
  | ReservationsCmd
  | List
  | Cleanup Text
  | Tee Text
  | PostCmd Text [Text]
  | BoardCmd Int Bool
  | Box Text Int Int
  | Config (Maybe Bool)
  | Install
  | Hook HookEvent
  deriving (Show)

commandParser :: Parser Command
commandParser = hsubparser
  ( command "init" (info initParser (progDesc "Initialize an agent"))
  <> command "files" (info filesParser (progDesc "File claim operations"))
  <> command "commit" (info commitParser (progDesc "Commit claimed files"))
  <> command "reserve" (info reserveParser (progDesc "Reserve a shared resource"))
  <> command "release" (info releaseParser (progDesc "Release a shared resource"))
  <> command "reservations" (info reservationsParser (progDesc "Show resource reservations"))
  <> command "list" (info listParser (progDesc "List all agents"))
  <> command "cleanup" (info cleanupParser (progDesc "Clean up an agent"))
  <> command "post" (info postParser (progDesc "Post a message for all agents on the board"))
  <> command "board" (info boardParser (progDesc "Show the latest on the message board"))
  <> command "config" (info configParser (progDesc "Show your options on this computer, or change one"))
  <> command "box" (info boxParser (progDesc "Give the shell that runs this a memory limit (the hook puts it before commands)"))
  <> command "tee" (info teeParser (progDesc "Tee stdin to stdout and log"))
  <> command "install" (info installParser (progDesc "Install hooks and config into current repo"))
  <> command "hook" (info hookParser (progDesc "Run by Claude Code's hooks (set up by install)"))
  )

initParser :: Parser Command
initParser = Init
  <$> optional (argument (T.pack <$> str) (metavar "HASH"))
  <*> optional (option (T.pack <$> str)
      ( long "name"
      <> metavar "NAME"
      <> help "Human-readable name for this agent (can be used instead of hash)" ))

filesParser :: Parser Command
filesParser = hsubparser
  ( command "claim" (info filesClaimParser (progDesc "Claim files"))
  <> command "unclaim" (info filesUnclaimParser (progDesc "Unclaim files"))
  <> command "status" (info filesStatusParser (progDesc "Show file status"))
  )

filesClaimParser :: Parser Command
filesClaimParser = FilesClaim
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")
  <*> some (argument str (metavar "PATH..."))
  <*> switch (long "shared" <> help "Allow co-claiming with another agent")

filesUnclaimParser :: Parser Command
filesUnclaimParser = FilesUnclaim
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")
  <*> some (argument str (metavar "PATH..."))

filesStatusParser :: Parser Command
filesStatusParser = pure FilesStatus

commitParser :: Parser Command
commitParser = CommitCmd
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")
  <*> option (T.pack <$> str)
      ( short 'm'
      <> metavar "MESSAGE"
      <> help "Commit message" )

reserveParser :: Parser Command
reserveParser = ReserveCmd
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")
  <*> argument (T.pack <$> str) (metavar "RESOURCE")
  <*> optional (option auto
      ( long "ttl"
      <> metavar "SECONDS"
      <> help "TTL in seconds (default from resources.json)" ))
  <*> option auto
      ( long "timeout"
      <> value 30
      <> metavar "SECONDS"
      <> help "Timeout waiting for resource (default 30)" )
  <*> switch (long "renew" <> help "Atomically release before re-reserving (avoids race condition)")

releaseParser :: Parser Command
releaseParser = ReleaseCmd
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")
  <*> argument (T.pack <$> str) (metavar "RESOURCE")

reservationsParser :: Parser Command
reservationsParser = pure ReservationsCmd

listParser :: Parser Command
listParser = pure List

cleanupParser :: Parser Command
cleanupParser = Cleanup
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")

teeParser :: Parser Command
teeParser = Tee
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")

postParser :: Parser Command
postParser = PostCmd
  <$> argument (T.pack <$> str) (metavar "AGENT" <> help "The agent's hash or name, or \"me\" for this Claude Code session")
  <*> some (argument (T.pack <$> str) (metavar "MESSAGE"))

boardParser :: Parser Command
boardParser = BoardCmd
  <$> option auto
      ( long "last"
      <> value 20
      <> metavar "N"
      <> help "How many posts (default 20; the last 200 are kept)" )
  <*> switch (long "json" <> help "As JSON")

configParser :: Parser Command
configParser = Config <$> optional (hsubparser
  ( command "memory-limit" (info (argument onOff (metavar "on|off")) (progDesc "A memory limit for the agents' shell commands, in all projects (Linux with systemd)")) ))
  where onOff = eitherReader $ \s -> case s of
          "on"  -> Right True
          "off" -> Right False
          _     -> Left "on or off"

boxParser :: Parser Command
boxParser = Box
  <$> argument (T.pack <$> str) (metavar "NAME")
  <*> argument auto (metavar "MB" <> help "The limit")
  <*> argument auto (metavar "TOTAL" <> help "The limit of all boxes together, in MB")

installParser :: Parser Command
installParser = pure Install

hookParser :: Parser Command
hookParser = Hook <$> hsubparser
  ( command "session-start" (info (pure SessionStart) (progDesc "Register the session"))
  <> command "pre-edit" (info (pure PreEdit) (progDesc "Claim the file about to be edited"))
  <> command "pre-shell" (info (pure PreShell) (progDesc "Give the command about to run a memory limit"))
  <> command "prompt" (info (pure Prompt) (progDesc "Tell the session what's new on the board"))
  <> command "post-tool" (info (pure PostTool) (progDesc "The same, and release committed files after a git commit"))
  <> command "post-bash" (info (pure PostTool) (progDesc "The name of post-tool in version 0.2"))
  <> command "session-end" (info (pure SessionEnd) (progDesc "Unregister the session"))
  )

versionOption :: Parser (a -> a)
versionOption = infoOption ("claude-collab " ++ showVersion version)
  (long "version" <> help "Show the version")

opts :: ParserInfo Command
opts = info (commandParser <**> helper <**> versionOption)
  ( fullDesc
  <> progDesc "Multi-agent coordination tool for Claude Code"
  <> header "claude-collab - coordinate multiple Claude Code agents" )

main :: IO ()
main = do
  -- The same everywhere, whatever the system's language settings
  setLocaleEncoding utf8
  setFileSystemEncoding utf8
  hSetEncoding stdout utf8
  hSetEncoding stderr utf8
  cmd <- execParser opts
  run cmd `catches`
    [ Handler $ \(code :: ExitCode) -> throwIO code
    , Handler $ \(e :: SomeException) -> do
        BL8.putStrLn $ encode $ object ["ok" .= False, "error" .= displayException e]
        exitWith (ExitFailure 1)
    ]

-- | Everything runs from the repository's root, where the coordination files are.
run :: Command -> IO ()
-- It runs before any command, in any folder
run (Box box limit total) = cmdBox box limit total
-- The user's own options, in no project
run (Config change) = cmdConfig change
run cmd = do
  cwd <- getCurrentDirectory
  case cmd of
    -- A session may have changed folder; its project stays the same
    Hook _ -> lookupEnv "CLAUDE_PROJECT_DIR" >>= mapM_ setCurrentDirectory
    _      -> pure ()
  root <- repoRoot
  setCurrentDirectory root
  runCommand root cwd cmd

-- | Resolve the agent for all commands except Init (which creates the agent).
runCommand :: FilePath -> FilePath -> Command -> IO ()
runCommand root cwd cmd = case cmd of
  Init mbHash mbName          -> cmdInit mbHash mbName
  FilesClaim ref paths shared -> do
    h <- resolveAgent ref
    ps <- mapM (toRepoPath root cwd) paths
    cmdFilesClaim h ps shared
  FilesUnclaim ref paths      -> do
    h <- resolveAgent ref
    ps <- mapM (toRepoPath root cwd) paths
    cmdFilesUnclaim h ps
  FilesStatus                 -> cmdFilesStatus
  CommitCmd ref msg           -> resolveAgent ref >>= \h -> cmdCommit h msg
  ReserveCmd ref res ttl to r -> resolveAgent ref >>= \h -> cmdReserve h res ttl to r
  ReleaseCmd ref res          -> resolveAgent ref >>= \h -> cmdRelease h res
  ReservationsCmd             -> cmdReservations
  List                        -> cmdList
  Cleanup ref                 -> resolveAgent ref >>= cmdCleanup
  Tee ref                     -> resolveAgent ref >>= cmdTee
  PostCmd ref message         -> resolveAgent ref >>= \h -> cmdPost h (T.unwords message)
  BoardCmd count asJson       -> cmdBoard count asJson
  Box box limit total         -> cmdBox box limit total
  Config change               -> cmdConfig change
  Install                     -> cmdInstall
  Hook event                  -> runHook root cwd event
