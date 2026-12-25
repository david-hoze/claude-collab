{-# LANGUAGE TemplateHaskell #-}
module ClaudeCollab.Install (cmdInstall) where

import Control.Monad (filterM, unless)
import Data.Aeson
import Data.Aeson.Encode.Pretty (encodePretty)
import qualified Data.Aeson.KeyMap as KM
import qualified Data.ByteString as BS
import qualified Data.ByteString.Char8 as BS8
import qualified Data.ByteString.Lazy as BL
import Data.FileEmbed (embedFile)
import Data.Foldable (toList)
import Data.Text (Text)
import qualified Data.Text as T
import qualified Data.Vector as V
import System.Directory (createDirectoryIfMissing, doesFileExist, removeFile)
import System.IO (hFlush, stdout)

import ClaudeCollab.Memory (defaultMemorySettings, memoryPath)
import ClaudeCollab.Types (agentsBaseDir, defaultResources, resourcesPath)

-- | Set up the repository we're in. Running it again brings an older setup up
-- to date.
cmdInstall :: IO ()
cmdInstall = do
  putStrLn "Installing claude-collab into this repository..."
  createDirectoryIfMissing True agentsBaseDir

  BS.writeFile "CLAUDE_COLLAB.md" $(embedFile "docs/CLAUDE_COLLAB.md")
  putStrLn "  [+] CLAUDE_COLLAB.md"

  installSettings
  removeOldScripts

  resourcesExist <- doesFileExist resourcesPath
  if resourcesExist
    then putStrLn $ "  [=] " ++ resourcesPath ++ " already exists, skipping"
    else do
      BL.writeFile resourcesPath (encodePretty defaultResources <> "\n")
      putStrLn $ "  [+] " ++ resourcesPath ++ " (edit to match your project)"

  memoryExists <- doesFileExist memoryPath
  if memoryExists
    then putStrLn $ "  [=] " ++ memoryPath ++ " already exists, skipping"
    else do
      BL.writeFile memoryPath (encodePretty defaultMemorySettings <> "\n")
      putStrLn $ "  [+] " ++ memoryPath ++ " (memory limits for the agents' commands)"

  ignoreFiles
  appendMissing "CLAUDE.md" "CLAUDE_COLLAB" collabSection

  putStrLn ""
  putStrLn "Done. Start multiple Claude Code sessions to collaborate."
  hFlush stdout

-- | Add our hooks to the settings, keeping everything else in them.
installSettings :: IO ()
installSettings = do
  exists <- doesFileExist settingsPath
  current <- if exists then eitherDecodeStrict' <$> BS.readFile settingsPath
                       else pure (Right KM.empty)
  case current of
    Left err -> putStrLn $ "  [!] " ++ settingsPath ++ " isn't valid JSON, so no hooks were added: " ++ err
    Right settings -> do
      let updated = allowBox (addHooks settings)
      if updated == settings
        then putStrLn $ "  [=] " ++ settingsPath ++ " already has the hooks"
        else do
          BL.writeFile settingsPath (encodePretty updated <> "\n")
          putStrLn $ "  [+] " ++ settingsPath ++ " (hooks)"
  where settingsPath = ".claude/settings.json"

-- | The line the hook puts in front of commands shouldn't ask the user each time.
-- It only sets a limit; the command itself still goes through the permissions.
allowBox :: Object -> Object
allowBox settings = KM.insert "permissions" (Object (KM.insert "allow" (Array allowed) permissions)) settings
  where
    permissions = case KM.lookup "permissions" settings of
      Just (Object o) -> o
      _               -> KM.empty
    old = case KM.lookup "allow" permissions of
      Just (Array a) -> a
      _              -> V.empty
    rule = String "Bash(claude-collab box:*)"
    allowed = if rule `V.elem` old then old else V.snoc old rule

addHooks :: Object -> Object
addHooks settings = KM.insert "hooks" (Object (foldl add (KM.map withoutOurs old) hookEntries)) settings
  where
    old = case KM.lookup "hooks" settings of
      Just (Object o) -> o
      _               -> KM.empty
    add hooks (event, matcher, name) =
      let theirs = case KM.lookup event hooks of
            Just (Array entries) -> toList entries
            _                    -> []
      in KM.insert event (Array (V.fromList (theirs ++ [entry matcher name]))) hooks
    withoutOurs (Array entries) = Array (V.filter (not . isOurs) entries)
    withoutOurs v               = v
    entry :: Text -> Text -> Value
    entry matcher name = object $
      [ "matcher" .= matcher | not (T.null matcher) ] ++
      [ "hooks" .= [ object [ "type" .= ("command" :: Text)
                            , "command" .= ("claude-collab hook " <> name) ] ] ]
    hookEntries =
      [ ("SessionStart", "", "session-start")
      , ("PreToolUse", "Edit|Write|MultiEdit|NotebookEdit", "pre-edit")
      , ("PreToolUse", "Bash|Monitor", "pre-shell")
      , ("PostToolUse", "Bash|Edit|Write|MultiEdit|NotebookEdit", "post-tool")
      , ("PostToolUseFailure", "Bash", "post-tool")
      , ("UserPromptSubmit", "", "prompt")
      , ("SessionEnd", "", "session-end")
      ]

-- | A hook entry of this version, or of 0.1, which used scripts.
isOurs :: Value -> Bool
isOurs v = any (`T.isInfixOf` text) ("claude-collab hook " : map T.pack oldScripts)
  where
    text = T.unwords (strings v)
    strings (String s) = [s]
    strings (Array a)  = concatMap strings (toList a)
    strings (Object o) = concatMap strings (KM.elems o)
    strings _          = []

oldScripts :: [FilePath]
oldScripts = ["session-start-init.sh", "pre-edit-claim.sh", "session-end-cleanup.sh"]

removeOldScripts :: IO ()
removeOldScripts = do
  old <- filterM doesFileExist (map (".claude/hooks/" ++) oldScripts)
  mapM_ removeFile old
  unless (null old) $ putStrLn "  [-] The hook scripts of version 0.1"

-- | Append text to a file (created if missing) that doesn't mention the marker.
appendMissing :: FilePath -> BS.ByteString -> [BS.ByteString] -> IO ()
appendMissing path marker newLines = do
  exists <- doesFileExist path
  old <- if exists then BS.readFile path else pure BS.empty
  if marker `BS.isInfixOf` old
    then putStrLn $ "  [=] " ++ path ++ " already set up"
    else do
      let gap | BS.null old                 = ""
              | "\n" `BS.isSuffixOf` old    = "\n"
              | otherwise                   = "\n\n"
      BS.writeFile path (old <> gap <> BS8.unlines newLines)
      putStrLn $ "  [+] " ++ path

-- | Keep our changing files out of git. An older version's lines are completed.
ignoreFiles :: IO ()
ignoreFiles = do
  exists <- doesFileExist ".gitignore"
  old <- if exists then BS.readFile ".gitignore" else pure BS.empty
  let missing = filter (not . (`BS.isInfixOf` old)) ignoreLines
      begin | BS.null old || "\n" `BS.isSuffixOf` old = ""
            | otherwise                               = "\n"
      gap | length missing == length ignoreLines, not (BS.null old) = "\n"
          | otherwise                                               = ""
  if null missing
    then putStrLn "  [=] .gitignore already set up"
    else do
      BS.writeFile ".gitignore" (old <> begin <> gap <> BS8.unlines missing)
      putStrLn "  [+] .gitignore"

ignoreLines :: [BS.ByteString]
ignoreLines =
  [ "# claude-collab: who is working on what right now"
  , ".claude/agents/registry.json"
  , ".claude/agents/reservations.json"
  , ".claude/agents/board.json"
  , ".claude/agents/*.tmp"
  , ".claude/agents/*/output.log"
  ]

collabSection :: [BS.ByteString]
collabSection =
  [ "## Multi-Agent Collaboration"
  , ""
  , "Read and follow the instructions in CLAUDE_COLLAB.md for multi-agent coordination."
  ]
