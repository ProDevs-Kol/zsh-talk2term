# pro-7959-readme — real Talk2Term zsh plugin (v1.2.17 ref) session, recorded with VHS on the Co-CEO box.
# Sandbox cwd: /tmp/t2t-demo (sample files only). Output is unedited.
# The typed line starts with one space so zsh runs the t2t function directly instead of the
# accept-line ZLE widget (the widget path's prompt redraw overwrites the last output line; see evidence-zle-redraw-bug/).
Output pro-7959-readme.gif
Output pro-7959-readme.txt
Set Shell "zsh"
Set FontSize 20
Set Width 1000
Set Height 520
Set Padding 24
Set Theme "Catppuccin Mocha"
Set TypingSpeed 40ms
Hide
Type "source /home/box/.oh-my-zsh/custom/plugins/talk2term/talk2term.plugin.zsh; cd /tmp/t2t-demo; PROMPT='%F{blue}%1~%f $ '; clear"
Enter
Show
Sleep 500ms
Type " t2t 3 biggest files under this folder, human sizes"
Sleep 400ms
Enter
Wait+Screen@40s /Execute\?/
Sleep 1.2s
Type "y"
Wait+Line@25s /t2t-demo \$/
Sleep 3s
